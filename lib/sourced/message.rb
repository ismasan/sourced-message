# frozen_string_literal: true

require 'securerandom'
require 'plumb'
require 'fugit'

module Sourced
  # Canonical message class, shared by Sourced and Sidereal.
  #
  # A message has no +stream_id+ or +seq+ — it goes into a flat, globally-ordered
  # log. Supports +causation_id+ / +correlation_id+ for tracing causal chains.
  #
  # Define message types via {.define}:
  #
  #   CourseCreated = Sourced::Message.define('course.created') do
  #     attribute :course_name, String
  #   end
  #
  # Subclasses (e.g. {Sourced::Command}, {Sourced::Event}, +Sidereal::Message+)
  # all share one **top-level registry rooted at {Sourced::Message}**:
  # {Registry#[]} recurses downward into subclass registries, so
  # +Sourced::Message.registry[type]+ resolves a type registered under any
  # subclass. Resolve from this root to see the whole tree.
  class Message < Plumb::Types::Data
    VERSION = '0.6.0'

    EMPTY_ARRAY = [].freeze

    # Plumb types used to define the message attributes. Nested under the class
    # so it never collides with the +Sourced::Types+ (sourced gem) or
    # +Sidereal::Types+ modules.
    module Types
      include Plumb::Types

      # Accepts a UUID string or generates a new one when none is provided.
      AutoUUID = UUID::V4.default { SecureRandom.uuid }

      # A JSON value, with Symbol-keyed objects at every depth. Typed all the way
      # down so a codec decodes nested keys too. The self-references are deferred
      # inside the union, not the constant itself: naming a type here freezes it,
      # and a frozen Deferred can't materialize.
      JSONValue = String | Numeric | Boolean | Nil |
                  Array[Any.defer { JSONValue }] | Hash[Symbol, Any.defer { JSONValue }]

      Metadata = Hash[Symbol, JSONValue]

      # Key/value pairs a store can index alongside the payload's. Values are Strings.
      Tags = Hash[Symbol, String]

      # Metadata key {Plumb::Composable#reference} marks a type with.
      REFERENCE_KEY = :_src_reference

      # What a reference can be: a value with one string form.
      Referenceable = String | Integer | Nil

      NullableUUID = UUID::V4 | Nil

      # Whether +type+'s values can be references: Strings or Integers, nil allowed.
      # @param type [Plumb::Composable]
      # @return [Boolean]
      def self.referenceable?(type)
        !Plumb::Subtyping.subtype?(type, Nil) && Plumb::Subtyping.subtype?(type, Referenceable)
      end

      # Whether an attribute of +type+ is a reference: a UUID (nil allowed), or a
      # type marked with {Plumb::Composable#reference}.
      # @param type [Plumb::Composable]
      # @return [Boolean]
      def self.reference?(type)
        return false unless referenceable?(type)

        Plumb::Subtyping.subtype?(type, NullableUUID) || type.metadata[REFERENCE_KEY] == true
      end
    end

    # Raised by {Plumb::Composable#reference} for a type whose values aren't
    # Strings or Integers.
    ReferenceTypeError = Class.new(ArgumentError)

    unless Plumb::Composable.method_defined?(:reference)
      # +Types::String.reference+: marks the type's attribute as a reference to
      # something (an id, a name), one {.reference_attribute_names} lists. Only
      # Strings and Integers (nil allowed) can be references.
      Plumb.policy(:reference, helper: true) do |type|
        unless Types.referenceable?(type)
          raise ReferenceTypeError, "#{type.inspect} can't be a reference: only Strings and Integers can"
        end

        type.metadata(Types::REFERENCE_KEY => true)
      end
    end

    # Raised by {.from} when a type string isn't registered.
    UnknownMessageError = Class.new(ArgumentError)
    # Raised by {#with_tags} when a tag names a payload attribute with a different value.
    TagConflictError = Class.new(ArgumentError)
    # Raised by {#at} when a message would be scheduled in the past.
    PastMessageDateError = Class.new(ArgumentError)
    # Raised by {Registry} when two classes with different names claim one type string.
    DuplicateTypeError = Class.new(ArgumentError)
    LaxTime = Types::Time | Types::String.build(::Time, :parse).policy(:rescue, ::ArgumentError)

    # Messages are immutable all the way down: a message's attribute values,
    # and the strings, arrays, hashes and sets in them, are frozen. Unfrozen
    # values are copied, not frozen in place, so a caller's own array passed
    # in a payload stays theirs. Structs (+Plumb::Attributes+) are left as
    # they are: payload structs ({Payload} and nested +attribute :x do+
    # blocks) freeze their own values.
    module DeepFreeze
      # @param value [Object]
      # @return [Object] +value+, or a frozen copy of it
      def self.call(value)
        case value
        when ::String then value.frozen? ? value : -value
        when ::Array then same_or(value, value.map { |v| call(v) })
        when ::Hash then hash(value)
        when ::Set then value.frozen? && value.all? { |v| call(v).equal?(v) } ? value : ::Set.new(value.map { |v| call(v) }).freeze
        else value
        end
      end

      # @param value [Hash]
      # @return [Hash] frozen, with frozen values
      def self.hash(value)
        copy = value.transform_values { |v| call(v) }
        value.frozen? && copy.all? { |k, v| v.equal?(value[k]) } ? value : copy.freeze
      end

      def self.same_or(value, copy)
        value.frozen? && copy.each_with_index.all? { |v, i| v.equal?(value[i]) } ? value : copy.freeze
      end
      private_class_method :same_or
    end

    attribute :id, Types::AutoUUID
    attribute :type, Types::String.present
    attribute? :causation_id, Types::UUID::V4
    attribute? :correlation_id, Types::UUID::V4
    # Kept to the microsecond, as Plumb::Codec::JSON encodes it, so a message equals
    # itself read back from JSON (Linux clocks have nanoseconds).
    attribute :created_at, LaxTime.default { Time.now }.transform(::Time) { |t| t.floor(6) }
    attribute :metadata, Types::Metadata.default(Plumb::BLANK_HASH)
    # Envelope, not payload: {#correlate} leaves the target's tags alone, so they
    # never pass on to messages produced in reaction.
    attribute :tags, Types::Tags.default(Plumb::BLANK_HASH)
    attribute :payload, Types::Static[nil]

    # Lookup table mapping type strings to message subclasses.
    #
    # Registering a type again replaces its class: a code reloader redefines a
    # constant, and specs define throwaway anonymous messages reusing type
    # strings. Two classes with different permanent names claiming one type are
    # a bug, and raise {DuplicateTypeError}. {.define} registers a class before
    # it's assigned to its constant, so the replaced class is kept until its
    # successor has a name, and compared on the next registration or lookup.
    class Registry
      # @param message_class [Class] the root message class for this registry
      def initialize(message_class)
        @message_class = message_class
        @lookup = {}
        @replaced = {}
      end

      # @return [Array<String>] registered type strings
      def keys = @lookup.keys

      # @return [Array<Class>] direct subclasses of the root message class
      def subclasses = message_class.subclasses

      # Register a message class under a type string.
      #
      # @param key [String] message type string
      # @param klass [Class] message subclass
      # @raise [DuplicateTypeError] if a class with a different name holds the type
      def []=(key, klass)
        check!(key)
        previous = @lookup[key]
        if previous && named(previous) && !previous.equal?(klass)
          duplicate!(key, previous, klass) if named(klass) && named(klass) != named(previous)
          @replaced[key] = previous unless named(klass)
        end
        @lookup[key] = klass
      end

      # Look up a message class by type string.
      # Searches this registry first, then recurses into subclass registries.
      #
      # @param key [String] message type string
      # @return [Class, nil]
      # @raise [DuplicateTypeError] if a class with a different name holds the type
      def [](key)
        check!(key) unless @replaced.empty?
        klass = lookup[key]
        return klass if klass

        subclasses.each do |c|
          klass = c.registry[key]
          return klass if klass
        end
        nil
      end

      # All registered message classes across this registry and subclass registries.
      #
      # @return [Enumerator<Class>] if no block given
      # @yield [Class] each registered message class
      # @raise [DuplicateTypeError] if a class with a different name holds a type
      def all(&block)
        return enum_for(:all) unless block

        @replaced.keys.each { |key| check!(key) }
        lookup.each_value(&block)
        subclasses.each { |c| c.registry.all(&block) }
      end

      private

      attr_reader :lookup, :message_class

      # Compare the class a type replaced with the one holding it, once the latter has a name.
      def check!(key)
        replaced = @replaced[key]
        return unless replaced

        current = @lookup[key]
        return unless named(current)

        @replaced.delete(key)
        duplicate!(key, replaced, current) unless named(current) == named(replaced)
      end

      # A class's permanent name. A constant set in an anonymous module has a
      # temporary one (+"#<Class:0x...>::Foo"+) until the module is named.
      def named(klass)
        name = klass.name
        name unless name.nil? || name.start_with?('#<')
      end

      def duplicate!(key, registered, klass)
        raise DuplicateTypeError, "message type #{key.inspect} is claimed by both #{registered.name} and #{klass.name}"
      end
    end

    # @return [Registry] the message type registry for this class
    def self.registry
      @registry ||= Registry.new(self)
    end

    # Base class for typed message payloads.
    #
    # Frozen all the way down (see {DeepFreeze}), as are the structs its nested
    # +attribute :x do+ blocks define, which subclass it.
    class Payload < Plumb::Types::Data
      def self.__plumb_struct_class__ = Payload

      # +reference :account_name, String+ is
      # +attribute :account_name, Types::String.reference+.
      # @param name [Symbol, String] attribute name, +?+-suffixed when optional
      # @param type [Plumb::Composable, Class]
      def self.reference(name, type = Types::String)
        attribute(name, Plumb::Composable.wrap(type).reference)
      end

      # +reference?+ is to {.reference} what +attribute?+ is to +attribute+.
      def self.reference?(name, type = Types::String)
        attribute?(name, Plumb::Composable.wrap(type).reference)
      end

      # @return [Array<Symbol>] the attributes that are references (see {Types.reference?})
      def self.reference_attribute_names
        _schema.to_h.filter_map { |key, type| key.to_sym if Types.reference?(type) }
      end

      # @param key [Symbol] attribute name
      # @return [Object] attribute value
      def [](key) = attributes[key]

      # @see Hash#fetch
      def fetch(...) = to_h.fetch(...)

      private

      def prepare_attributes(attrs) = DeepFreeze.hash(attrs)
    end

    # Define a new message type. Registers it in the {.registry} and
    # optionally defines a typed payload.
    #
    # @param type_str [String] unique message type identifier (e.g. 'course.created')
    # @yield optional block to define payload attributes via +attribute+ DSL
    # @return [Class] the new message subclass
    #
    # @example
    #   UserJoined = Sourced::Message.define('user.joined') do
    #     attribute :course_name, String
    #     attribute :user_id, String
    #   end
    def self.define(type_str, &payload_block)
      type_str.freeze unless type_str.frozen?

      registry[type_str] = Class.new(self) do
        def self.node_name = :data
        define_singleton_method(:type) { type_str }

        attribute :type, Types::Static[type_str]
        if block_given?
          payload_class = Class.new(Payload, &payload_block)
          const_set(:Payload, payload_class)
          attribute :payload, payload_class
          names = payload_class._schema.to_h.keys.map(&:to_sym).freeze
          define_singleton_method(:payload_attribute_names) { names }
          references = payload_class.reference_attribute_names.freeze
          define_singleton_method(:reference_attribute_names) { references }
        end
      end
    end

    # Instantiate the correct message subclass from a hash with a +:type+ key.
    #
    # Resolve from the root ({Sourced::Message}) to see types registered under
    # any subclass — that's how a cross-process transport reconstructs both
    # Sourced and Sidereal message types from one registry.
    #
    # @param attrs [Hash] must include +:type+ matching a registered type string
    # @return [Message] instance of the appropriate subclass
    # @raise [UnknownMessageError] if the type string is not registered
    def self.from(attrs)
      klass = registry[attrs[:type]]
      raise UnknownMessageError, "Unknown message type: #{attrs[:type]}" unless klass

      klass.new(attrs)
    end

    def initialize(attrs = {})
      attrs = attrs.merge(payload: {}) unless attrs[:payload]
      super(attrs)
    end

    # Identity implementation of the +to_message+ contract — see {.===} and any
    # wrapper (e.g. +Sourced::PositionedMessage#to_message+).
    def to_message = self

    # Make +case/when+ transparent to a wrapper implementing +#to_message+.
    # Ruby's default +Module#===+ is implemented in C and ignores +is_a?+
    # overrides, so wrapped messages would otherwise fall through.
    def self.===(other)
      return true if super
      return false unless other.respond_to?(:to_message)

      unwrapped = other.to_message
      !unwrapped.equal?(other) && super(unwrapped)
    end

    def with_metadata(meta = {})
      return self if meta.empty?

      with(metadata: metadata.merge(meta))
    end

    # A copy with +tags+ merged in, values stringified.
    #
    # @param tags [Hash{Symbol => #to_s}]
    # @return [Message]
    # @raise [TagConflictError] if a tag names a payload attribute with a different value
    def with_tags(**tags)
      return self if tags.empty?

      tags = tags.transform_values(&:to_s)
      declared = self.class.payload_attribute_names
      tags.each do |key, value|
        next unless declared.include?(key)
        next if payload[key].to_s == value

        raise TagConflictError,
              "#{type} tag #{key}: #{value.inspect} conflicts with its payload value #{payload[key].inspect}"
      end

      with(tags: self.tags.merge(tags))
    end

    def with_payload(attrs = {})
      hash = to_h
      (hash[:payload] ||= {}).merge!(attrs)
      self.class.new(hash)
    end

    # Return a copy with +created_at+ set to a future instant. Three
    # accepted forms:
    #
    # - +Time+ / +DateTime+ / anything with +<+ — used as the absolute
    #   target.
    # - +Integer+ — interpreted as seconds; added to +Time.now+.
    # - +String+ — parsed via +Fugit.parse_duration+ as a duration (e.g.
    #   +'5m'+, +'1h30m'+, +'PT5M'+), up to weeks, and its seconds added to
    #   +Time.now+. Months and years aren't a fixed number of seconds, so
    #   they raise +ArgumentError+.
    #
    # Raises {PastMessageDateError} when the resolved target is
    # before +created_at+.
    def at(value)
      target = case value
               when Integer
                 Time.now + value
               when String
                 Time.now + duration_seconds(value)
               else
                 value
               end

      if target < created_at
        raise PastMessageDateError, "Message #{type} can't be delayed to a date in the past"
      end

      with(created_at: target)
    end

    alias in at

    # Metadata key under which {#correlate} records the {#correlation_type}.
    CORRELATION_TYPE_KEY = :correlation_type

    # Metadata key for what belongs to this message only: {#correlate} never
    # copies the source's into the target, and keeps the target's own.
    LOCAL_METADATA_KEY = :__local

    # The type of the message at the root of this message's causal chain —
    # the type counterpart of {#correlation_id}.
    #
    # A message that was not produced by {#correlate} is its own root, so
    # this is its own {#type}. A correlated message inherits its source's
    # +correlation_type+, so every consequence of a command — the events it
    # produced, the commands those events triggered, their events in turn —
    # answers with the originating command's type. This is what lets a
    # subscriber that only knows the command it sent recognise everything
    # that came of it, without knowing the shape of each downstream message.
    #
    # Setting +metadata[:correlation_type]+ explicitly on a message before it
    # is correlated starts a new chain from it: the target's own metadata wins
    # the merge in {#correlate}.
    #
    # @return [String] a message type string
    def correlation_type
      metadata.fetch(CORRELATION_TYPE_KEY, type)
    end

    # Set causation and correlation IDs on another message, establishing
    # a causal link from this message to +message+. Merges metadata, with the
    # target's keys winning, and records this message's {#correlation_type}
    # under {CORRELATION_TYPE_KEY} unless the target already carries one. The
    # source's {LOCAL_METADATA_KEY} is left out.
    #
    # @param message [Message] the message to correlate
    # @return [Message] a copy of +message+ with causation/correlation set
    #
    # @example
    #   caused = source_event.correlate(SomeCommand.new(payload: { ... }))
    #   caused.causation_id  # => source_event.id
    #   caused.correlation_id # => source_event.correlation_id
    #   caused.correlation_type # => source_event.correlation_type
    def correlate(message)
      attrs = {
        causation_id: id,
        correlation_id: correlation_id,
        metadata: { CORRELATION_TYPE_KEY => correlation_type }
          .merge(metadata.except(LOCAL_METADATA_KEY))
          .merge(message.metadata || Plumb::BLANK_HASH)
      }
      message.with(attrs)
    end

    # Returns the declared payload attribute names for this message class.
    # Subclasses created via {.define} override this with a cached frozen array.
    #
    # @return [Array<Symbol>] attribute names (e.g. +[:course_name, :user_id]+)
    def self.payload_attribute_names = EMPTY_ARRAY

    # The payload attributes that are references to something: UUIDs, and those
    # declared with +reference+ or a +.reference+ type. What a store indexes the
    # message by. Subclasses created via {.define} override this with a cached
    # frozen array.
    #
    # @example
    #   DoSomething = Sourced::Message.define('do.something') do
    #     attribute :user_id, Types::UUID::V4                # a reference
    #     attribute :account_name, Types::String.reference   # a reference
    #     reference :region, String                          # a reference
    #     attribute :amount, Integer                         # not a reference
    #   end
    #   DoSomething.reference_attribute_names # => [:user_id, :account_name, :region]
    #
    # @return [Array<Symbol>]
    def self.reference_attribute_names = EMPTY_ARRAY

    private

    # Hook called by Plumb after schema parsing, when +:id+ has been resolved.
    # Defaults +causation_id+ and +correlation_id+ to the message's own +id+,
    # and freezes the attributes (see {DeepFreeze}).
    def prepare_attributes(attrs)
      attrs[:correlation_id] = attrs[:id] unless attrs[:correlation_id]
      attrs[:causation_id] = attrs[:id] unless attrs[:causation_id]
      DeepFreeze.hash(attrs)
    end

    # A duration string's seconds, up to weeks.
    def duration_seconds(value)
      duration = Fugit.parse_duration(value) or
        raise ArgumentError,
              "Message#at: String argument must be an ISO8601 / Fugit duration " \
              "(e.g. '5m', 'PT1H30M'); got #{value.inspect}"
      if duration.h.key?(:yea) || duration.h.key?(:mon)
        raise ArgumentError,
              "Message#at: can't delay by months or years, which vary in length; " \
              "give days (e.g. '30d'); got #{value.inspect}"
      end

      duration.to_sec
    end
  end

  class Command < Message; end
  class Event < Message; end
end

# Required here so `require 'sourced/message'` gives you the whole gem.
require 'sourced/message/codec'
require 'sourced/message/json_codec'
require 'sourced/message/forms_codec'
