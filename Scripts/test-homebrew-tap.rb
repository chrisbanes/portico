#!/usr/bin/env ruby

# The release lane refuses to run outside GitHub Actions. Fastlane is not loaded:
# the DSL is stubbed here, and every side effect raises instead of happening.

require "fileutils"

class UserError < StandardError; end
class SideEffect < StandardError; end

module UI
  def self.user_error!(message)
    raise UserError, message
  end
end

LANES = {}

def default_platform(_name); end
def opt_out_usage; end
def desc(_text); end
def platform(_name); yield; end
def lane(name, &block)
  LANES[name] = block
end

load File.expand_path("../fastlane/Fastfile", __dir__)

# Stubbed after loading so these replace the real helpers too.
%i[
  sh github_api set_github_release app_store_connect_api_key build_mac_app notarize
  run_tests build update_homebrew_tap remove_state_root
].each do |name|
  define_method(name) { |*, **, &_| raise SideEffect, name.to_s }
end
%i[rm_rf rm_f mkdir_p cp_r].each do |name|
  FileUtils.define_singleton_method(name) { |*, **| raise SideEffect, "FileUtils.#{name}" }
end
File.define_singleton_method(:write) { |*, **| raise SideEffect, "File.write" }

def release_outcome(github_actions)
  ENV["GITHUB_ACTIONS"] = github_actions
  LANES.fetch(:release).call({ version: "0.1.0" })
  "returned"
rescue UserError => e
  "refused: #{e.message}"
rescue SideEffect => e
  "side effect: #{e.message}"
end

REFUSAL = "refused: The release lane runs only on GitHub Actions"

[nil, "", "false"].each do |value|
  outcome = release_outcome(value)
  abort "GITHUB_ACTIONS=#{value.inspect}: expected a refusal, got #{outcome}" unless outcome == REFUSAL
end

outcome = release_outcome("true")
abort "GITHUB_ACTIONS=true: expected to get past the guard, got #{outcome}" unless outcome == "side effect: sh"

puts "Release lane guard passed"
