begin
  require 'rufus-lua'
  RUFUS_LUA_LOADED = true
rescue StandardError => ex
  RUFUS_LUA_LOADED = false
  STDERR.puts "Failed to load rufus-lua: Exception was #{ex.inspect}"
end

require 'json'
require 'digest'

module MockRedisLuaExtension
  class InvalidCommand < StandardError; end
  class InvalidDataType < StandardError; end

  LIMIT_CMDS = [
    'zrangebyscore',
    'zrangebylex',
    'zrevrangebyscore',
    'zrevrangebylex'
  ].freeze

  WITHSCORES_CMDS = [
    'zrange',
    'zrangebyscore',
    'zrevrangebyscore'
  ].freeze

  def self.wrap(instance)
    if !instance.respond_to?(:mock_redis_lua_extension_enabled) && is_a_mock?(instance)
      class << instance
        if RUFUS_LUA_LOADED
          prepend(MockRedisLuaExtension)
        end
      end
    elsif !is_a_mock?(instance)
      raise ArgumentError, 'Can only wrap MockRedis instances'
    end
    instance
  end

  def self.is_a_mock?(instance)
    instance.class.ancestors.any? { |a| a.to_s == 'MockRedis' }
  end

  def mock_redis_lua_extension_enabled
    RUFUS_LUA_LOADED
  end

  def script(subcmd, *args)
    case subcmd.downcase.to_sym
    when :load
      args.count == 1 or raise ArgumentError, "Invalid args: #{args.inspect}"
      script = args.first
      Digest::SHA1.hexdigest(script).tap do |sha|
        script_catalog[sha] = script
      end
    when :flush
      @script_catalog = {}
      true
    when :exists
      args = args.first
      if args.is_a?(Array)
        args.map { |sha| script_catalog.include?(sha) }
      else
        script_catalog.include?(args)
      end
    else
      raise ArgumentError, "Invalid script command: #{subcmd}"
    end
  end

  def evalsha(sha, keys=nil, argv=nil, **args)
    if script(:exists, sha)
      eval(script_catalog[sha], keys, argv, **args)
    else
      raise ArgumentError, "NOSCRIPT No matching script. Please use EVAL."
    end
  end

  def eval(script, keys=nil, argv=nil, **args)
    keys, argv = keys_and_argv(keys, argv, args)
    LuaRuntime.call(self, script, keys, argv) { |result| marshal_lua_return_to_ruby(result) }
  end

  # One Lua state per thread, shared by every MockRedis instance on that thread, with the Ruby callbacks bound
  # once and each script compiled once. Each call binds redis.call to the calling MockRedis instance and runs
  # with its own globals table (falling back to the shared globals), so KEYS, ARGV and any globals a script
  # assigns do not leak into later calls.
  #
  # rufus-lua never releases the registry references it creates for tables read back into Ruby, so a state is
  # closed and replaced after CALLS_PER_STATE calls to keep its memory bounded.
  class LuaRuntime
    CallContext = Struct.new(:redis)
    THREAD_VARIABLE = :mock_redis_lua_extension_runtime
    CALLS_PER_STATE = 1_000

    INVOKE_WITH_SETFENV = <<~'LUA'
      local loadstring, setfenv, setmetatable, assert, globals = loadstring, setfenv, setmetatable, assert, _G
      local scripts = {}
      return function(id, source, keys, argv)
        local script = scripts[id]
        if not script then
          script = assert(loadstring(source, "line"))
          scripts[id] = script
        end
        return setfenv(script, setmetatable({ KEYS = keys, ARGV = argv }, { __index = globals }))()
      end
    LUA

    INVOKE_WITH_ENV_UPVALUE = <<~'LUA'
      local load, setmetatable, assert, globals = load, setmetatable, assert, _G
      local scripts = {}
      return function(id, source, keys, argv)
        local script = scripts[id]
        if not script then
          script = assert(load("return function(_ENV, ...) " .. source .. "\nend", "line", "t"))()
          scripts[id] = script
        end
        return script(setmetatable({ KEYS = keys, ARGV = argv }, { __index = globals }))
      end
    LUA

    attr_reader :calls, :depth

    def initialize
      @state = Rufus::Lua::State.new
      @context = CallContext.new
      @script_ids = {}
      @calls = 0
      @depth = 0
      self.class.bind_callbacks(@state, @context)
      @invoke = @state.eval(@state.eval("return setfenv ~= nil") ? INVOKE_WITH_SETFENV : INVOKE_WITH_ENV_UPVALUE)
      ObjectSpace.define_finalizer(self, self.class.closer(@state))
    end

    def call(redis, script, keys, argv)
      @calls += 1
      @depth += 1
      previous_redis = @context.redis
      @context.redis = redis
      id = @script_ids[script]
      if id
        @invoke.call(id, nil, keys, argv)
      else
        id = @script_ids.size + 1
        result = @invoke.call(id, script, keys, argv)
        @script_ids[script] = id
        result
      end
    ensure
      @context.redis = previous_redis
      @depth -= 1
    end

    def close
      ObjectSpace.undefine_finalizer(self)
      @state.close
    end

    def abandon
      ObjectSpace.undefine_finalizer(self)
    end

    class << self
      def call(redis, script, keys, argv)
        thread = Thread.current
        runtime = thread.thread_variable_get(THREAD_VARIABLE) || thread.thread_variable_set(THREAD_VARIABLE, new)
        begin
          result = yield runtime.call(redis, script, keys, argv)
        rescue Exception
          # A Ruby exception raised from a callback unwinds through lua_pcall without Lua's own error handling,
          # which can leave the state's call stack inconsistent, so the state is leaked rather than reused or closed.
          runtime.abandon
          thread.thread_variable_set(THREAD_VARIABLE, nil)
          raise
        end
        if runtime.depth.zero? && runtime.calls >= CALLS_PER_STATE
          thread.thread_variable_set(THREAD_VARIABLE, nil)
          runtime.close
        end
        result
      end

      # Blocks here capture the class rather than a runtime or MockRedis instance, so the finalizer's
      # reference to the state does not keep either of them alive.
      def bind_callbacks(state, context)
        state.function('redis.call') { |cmd, *args| context.redis.send(:lua_bound_redis_call, cmd, *args) }
        state.function('redis.breakpoint') { context.redis.send(:lua_bound_breakpoint) }
        state.function('redis.debug') { |*args| context.redis.send(:lua_bound_debug, *args) }
        state.function('cjson.decode') { |arg| context.redis.send(:lua_bound_cjson_decode, arg) }
        state.function('cjson.encode') { |arg| context.redis.send(:lua_bound_cjson_encode, arg) }
      end

      def closer(state)
        proc { state.close }
      end
    end
  end

  private

  def script_catalog
    @script_catalog ||= {}
  end

  def lua_bound_breakpoint
    # Use redis commands such as `self.hgetall("key")` to debug
    binding.pry
  end

  def lua_bound_debug(*args)
    parsed_args = args.map { |arg| arg.is_a?(Rufus::Lua::Table) ? arg.to_ruby : arg }
    puts parsed_args.map(&:to_s).join(", ")
  end

  def lua_bound_redis_call(cmd, *args)
    cmd = cmd.downcase
    if valid_lua_bound_cmds.include?(cmd.to_sym)
      redis_call_from_lua(cmd, *args)
    else
      raise InvalidCommand, "Invalid command (cmd: #{cmd}, args: #{args.inspect})"
    end
  rescue InvalidDataType => ex
    raise InvalidCommand, "Invalid command (cmd: #{cmd}, args: #{args.inspect}) caused by #{ex.class}(#{ex.message})"
  end

  def lua_bound_cjson_decode(arg)
    JSON.parse(arg)
  end

  def lua_bound_cjson_encode(arg)
    case arg
    when String, Float, Integer, NilClass
      arg.to_json
    when Rufus::Lua::Table
      table_to_array_or_hash(arg).to_json
    else
      raise InvalidDataType, "Unexpected data type for cjson.encode: #{arg.inspect}"
    end
  end

  def keys_and_argv(keys, argv, args)
    keys = [] unless keys
    keys = args[:keys] if args[:keys]

    argv = [] unless argv
    argv = args[:argv] if args[:argv]

    [keys.map { |k| k.to_s }, argv.map { |a| a.to_s }]
  end

  def redis_call_from_lua(cmd, *args)
    redis_args = marshal_lua_args_to_redis(cmd, args)
    redis_result = self.send(cmd, *redis_args)
    marshal_redis_result_to_lua(redis_result, flatten_array: WITHSCORES_CMDS.include?(cmd.downcase))
  end

  def marshal_lua_args_to_redis(cmd, args)
    options, args = parse_options(cmd, args)
    converted_args = args.map do |arg|
      case arg
      when Float
        ((arg.round - arg).abs < Float::EPSILON) ? arg.to_i.to_s : arg.to_s
      when Integer
        args.to_s
      when String
        arg
      else
        raise InvalidDataType, "Lua redis() command arguments must be strings or numbers (was: #{args.inspect})"
      end
    end
    if options.any? { |_, v| v }
      converted_args + [options]
    else
      converted_args
    end
  end

  def parse_options(cmd, args)
    limit, args = if args[-3].to_s.downcase == 'limit' && LIMIT_CMDS.include?(cmd)
             [args[-2..-1], args[0...-3]]
           else
             [nil, args]
           end

    withscores, args = if args[-1].to_s.downcase == 'withscores' && WITHSCORES_CMDS.include?(cmd)
                         [true, args[0...-1]]
                       else
                         [nil, args]
                       end

    return { limit: limit, with_scores: withscores }, args
  end

  def marshal_redis_result_to_lua(result, **options)
    case result
    when nil
      false
    when true
      1
    when false
      0
    when Array
      options[:flatten_array] ? result.flatten : result
    when Integer, String
      result
    when Float
      result.to_s
    else
      raise InvalidDataType, "Unsupported type returned from redis (was: #{result.inspect})"
    end
  end

  def marshal_lua_return_to_ruby(arg)
    case arg
    when false
      nil
    when true
      1
    when Float, Integer
      arg.to_i
    when String, Array, nil
      arg
    when Rufus::Lua::Table
      table_to_array_or_status(arg)
    else
      raise InvalidDataType, "Unsupported type returned from script (was: #{arg.inspect})"
    end
  end

  def table_to_array_or_status(table)
    (1..table.keys.length).map do |i|
      marshal_lua_return_to_ruby(table[i.to_f])
    end.compact
  end

  def table_to_array_or_hash(table)
    if table.keys.all? { |k| k.is_a?(Numeric) && k >=0 }
      table.to_a
    else
      table.to_h
    end
  end

  def valid_lua_bound_cmds
    @valid_lua_bound_cmds ||= Hash[[
        #Hash commands
        :hdel, :hexists, :hget, :hgetall, :hincrby, :hincrbyfloat, :hkeys, :hlen,
        :hmget, :hmset, :hset, :hsetnx, :hstrlen, :hvals, :hscan,

        #Key commands
        :del, :dump, :exists, :expire, :expireat, :keys, :persist, :pexpire, :pexpireat,
        :pttl, :randomkey, :rename, :renamenx, :sort, :touch, :ttl, :type, :unlink,

        #List commands
        :blpop, :brpop, :brpoplpush, :lindex, :linsert, :llen, :lpop, :lpush, :lpushx,
        :lrange, :lrem, :lset, :ltrim, :rpop, :rpoplpush, :rpush, :rpushx,

        #Set commands
        :sadd, :scard, :sdiff, :sdiffstore, :sinter, :sinterstore, :sismember, :smembers,
        :smove, :spop, :srandmember, :srem, :sunion, :sunionstore, :sscan,

        #SortedSet commands
        :zadd, :zcard, :zcount, :zincrby, :zinterstore, :zlexcount, :zrange, :zrangebylex,
        :zrevrangebylex, :zrangebyscore, :zrank, :zrem, :zremrangebylex, :zremrangebyrank,
        :zremrangebyscore, :zrevrange, :zrevrangebyscore, :zrevrank, :zscore, :zunionstore,
        :zscan,

        #String commands
        :append, :bitcount, :bitfield, :bitop, :bitpos, :decr, :decrby, :get, :getbit,
        :getrange, :getset, :incr, :incrby, :incrbyfloat, :mget, :mset, :msetnx, :psetex,
        :publish, :set, :setbit, :setex, :setnx, :setrange, :strlen
    ].map {|cmd| [cmd, true] }]
  end
end
