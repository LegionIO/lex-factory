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

RSpec.describe Legion::Extensions::Factory::Actor::Factory do
  it 'retains the explicit internal subscription policy while its runner stays API-local' do
    expect(described_class.new.remote_invocable?).to be(true)
    expect(Legion::Extensions::Factory.remote_invocable?).to be(false)
  end
end
