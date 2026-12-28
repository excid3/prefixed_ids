require "prefixed_ids/version"
require "prefixed_ids/engine"

require "hashids"

module PrefixedIds
  class Error < StandardError; end

  autoload :PrefixId, "prefixed_ids/prefix_id"

  mattr_accessor :delimiter, default: "_"
  mattr_accessor :alphabet, default: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890"
  mattr_accessor :minimum_length, default: 24
  mattr_accessor :salt, default: ""

  mattr_accessor :models, default: {}

  def self.find(prefix_id)
    prefix, = split_id(prefix_id)
    models.fetch(prefix).find_by_prefix_id(prefix_id)
  rescue KeyError
    raise Error, "Unable to find model with prefix `#{prefix}`. Available prefixes are: #{models.keys.join(", ")}"
  end

  # Returns a decoded ID from a prefix_id
  def self.decode_prefix_id(prefix_id)
    return prefix_id if prefix_id.nil? || prefix_id.is_a?(Integer)
    return prefix_id unless models.keys.any? { |key| prefix_id.to_s.start_with?("#{key}#{delimiter}") }

    model_name, _ = split_id(prefix_id)

    models.fetch(model_name).decode_prefix_id(prefix_id)
  end

  # Splits a prefixed ID into its prefix and ID
  def self.split_id(prefix_id, delimiter = PrefixedIds.delimiter)
    prefix, _, id = prefix_id.to_s.rpartition(delimiter)
    [prefix, id]
  end

  def self.register_prefix(prefix, model:)
    # Compare names since code reloading creates a new class for the same model
    if (existing_model = PrefixedIds.models[prefix]) && existing_model.name != model.name
      raise Error, "Prefix #{prefix} already defined for model #{existing_model}"
    end

    PrefixedIds.models[prefix] = model
  end

  # Adds `has_prefix_id` method
  module Rails
    extend ActiveSupport::Concern

    included do
      class_attribute :_prefix_id
      class_attribute :_prefix_id_fallback
      class_attribute :_prefix_id_override_exists
    end

    class_methods do
      def has_prefix_id(prefix, override_find: true, override_param: true, override_exists: true, fallback: true, **options)
        include Attribute
        include Finder if override_find
        include ToParam if override_param

        self._prefix_id = PrefixId.new(self, prefix, **options)
        self._prefix_id_fallback = fallback
        self._prefix_id_override_exists = override_exists

        # Register with PrefixedIds to support PrefixedIds#find
        PrefixedIds.register_prefix(prefix.to_s, model: self)
      end
    end
  end

  # Decodes prefix IDs passed to `exists?` unless disabled with `override_exists: false`
  module Exists
    # Only Strings are decoded. Rails calls exists? internally with Integer IDs and conditions, so those pass through
    def exists?(conditions = :none)
      return super unless _prefix_id_override_exists && _prefix_id.present? && conditions.is_a?(String)

      id = _prefix_id.decode(conditions, fallback: _prefix_id_fallback)
      id.nil? ? false : super(id)
    end
  end

  # Included when a module uses `has_prefix_id`
  module Attribute
    extend ActiveSupport::Concern

    included do
      extend Exists
    end

    # Methods added to relations and has_many associations
    module RelationMethods
      include Exists

      # Without arguments, returns prefix IDs for the records in the relation
      def prefix_ids(ids = nil)
        klass.prefix_ids(ids || pluck(:id))
      end
    end

    class_methods do
      def find_by_prefix_id(id)
        find_by(id: _prefix_id.decode(id))
      end

      def find_by_prefix_id!(id)
        find_by!(id: _prefix_id.decode(id))
      end

      def prefix_id(id)
        _prefix_id.encode(id)
      end

      def prefix_ids(ids)
        ids.map { |id| prefix_id(id) }
      end

      def decode_prefix_id(id)
        _prefix_id.decode(id)
      end

      def decode_prefix_ids(ids)
        ids.map { |id| decode_prefix_id(id) }
      end

      def relation
        super.tap { |r| r.extend RelationMethods }
      end

      def has_many(*args, &block)
        options = args.extract_options!
        options[:extend] = Array(options[:extend]).push(RelationMethods)
        super(*args, **options, &block)
      end
    end

    def prefix_id
      _prefix_id.encode(id)
    end
  end

  module Finder
    extend ActiveSupport::Concern

    class_methods do
      def find(*ids)
        # Skip if model doesn't use prefixed ids
        return super if _prefix_id.blank?

        prefix_ids = ids.flatten.map do |id|
          prefix_id = _prefix_id.decode(id, fallback: _prefix_id_fallback)
          raise Error, "#{id} is not a valid prefix_id" if !_prefix_id_fallback && prefix_id.nil?

          prefix_id
        end
        prefix_ids = [prefix_ids] if ids.first.is_a?(Array)

        super(*prefix_ids)
      end

      def relation
        super.tap { |r| r.extend ClassMethods }
      end

      def belongs_to(name, *args, **options, &block)
        super

        reflection = reflect_on_association(name)
        return if reflection.polymorphic?

        # Skip helpers if the associated class can't be loaded yet, so Rails only raises when the association is used
        klass = begin
          reflection.klass
        rescue NameError
          nil
        end
        return if klass.nil? || klass._prefix_id.blank?

        generated_association_methods.class_eval <<-CODE, __FILE__, __LINE__ + 1
          def #{name}_prefix_id
            #{klass}._prefix_id.encode(#{reflection.foreign_key})
          end

          def #{name}_prefix_id=(prefix_id)
            decoded_id = #{klass}._prefix_id.decode(prefix_id, fallback: #{klass}._prefix_id_fallback)
            send("#{reflection.foreign_key}=", decoded_id)
          end
        CODE
      end

      def has_many(*args, &block)
        options = args.extract_options!
        options[:extend] = Array(options[:extend]).push(ClassMethods)
        super(*args, **options, &block)
      end
    end
  end

  # GlobalID finds records by regular IDs, which our `find` rejects with `fallback: false`, so use Rails' `find` for those models
  module GlobalIDLocator
    def locate(gid, *options)
      model_class = gid.model_class
      # GlobalID handles IDs that don't match the primary key
      return super unless rejects_regular_ids?(model_class) && Array(gid.model_id).size == Array(model_class.primary_key).size

      find_by_regular_ids(model_class, gid.model_id, options.first || {})
    end

    private

    def find_records(model_class, ids, options)
      return super if options[:ignore_missing] || !rejects_regular_ids?(model_class)

      find_by_regular_ids(model_class, ids, options)
    end

    # Models with their own `find`, or one from ApplicationRecord, keep using it
    def rejects_regular_ids?(model_class)
      return false unless model_class < Finder && !model_class._prefix_id_fallback

      find = model_class.method(:find)
      find.owner == Finder::ClassMethods && find.super_method.owner == ActiveRecord::Core::ClassMethods
    end

    def find_by_regular_ids(model_class, ids, options)
      records = model_class.all
      records = records.includes(options[:includes]) if options[:includes]
      ActiveRecord::FinderMethods.instance_method(:find).bind_call(records, ids)
    end
  end

  module ToParam
    extend ActiveSupport::Concern

    def to_param
      _prefix_id.encode(id)
    end
  end
end
