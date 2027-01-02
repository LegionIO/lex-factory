# frozen_string_literal: true

require 'spec_helper'

module Legion
  module Extensions
    module Actors
      Subscription = Class.new
    end
  end
end

require 'legion/extensions/factory/runners/factory'
load File.expand_path('../../../../../lib/legion/extensions/factory/actors/factory.rb', __dir__)
load File.expand_path('../../../../../lib/legion/extensions/factory/actors/receipt.rb', __dir__)

RSpec.describe Legion::Extensions::Factory::Actor::Factory do
  it 'retains the explicit internal subscription policy while its runner stays API-local' do
    expect(described_class.new.remote_invocable?).to be(true)
    expect(Legion::Extensions::Factory.remote_invocable?).to be(false)
  end
end

RSpec.describe Legion::Extensions::Factory::Actor::Receipt do
  it 'keeps native subscription dispatch and gates availability with the same settings as pickup' do
    actor = described_class.new
    actor.extend(Legion::Settings::Helper)
    expect(described_class.superclass).to eq(Legion::Extensions::Actors::Subscription)
    expect(described_class.instance_methods(false)).not_to include(:runner_class, :runner_function, :function, :action)
    expect(actor.generate_task?).to be(false)
    expect(actor.check_subtask?).to be(true)
    expect(Legion::Extensions::Factory.default_settings[:receipt][:enabled]).to be(true)
    expect(described_class.enabled).to be(true)
    Legion::Settings.with_overlay(extensions: { factory: { receipt: { enabled: false } } }) do
      expect(described_class.enabled).to be(false)
    end
    expect(described_class.enabled).to be(true)
  end
end
