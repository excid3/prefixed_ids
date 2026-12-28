module PrefixedIds
  class Engine < ::Rails::Engine
    initializer "prefixed_ids.model" do
      ActiveSupport.on_load(:active_record) do
        include PrefixedIds::Rails
      end
    end

    initializer "prefixed_ids.global_id" do
      if defined?(GlobalID::Locator::BaseLocator)
        GlobalID::Locator::BaseLocator.prepend PrefixedIds::GlobalIDLocator
      end
    end
  end
end
