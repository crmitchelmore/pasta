#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'release-apple'

module InternalIOSAlpha
  class Delivery
    def initialize(client:, version:, build:)
      @client = client
      @version = version
      @build = build
      pipeline = JSON.parse(File.read('Config/ReleasePipeline.json'))
      @app = AppleRelease.app_record(pipeline, 'alpha', 'ios')
      attributes = @client.get("/v1/apps/#{@app}").dig('data', 'attributes')
      raise 'Expected the Pasta iOS record' unless attributes&.fetch('bundleId', nil) == 'com.pasta.ios'
    end

    def build
      query = URI.encode_www_form('filter[app]' => @app, 'filter[version]' => @build,
                                 'filter[preReleaseVersion.version]' => @version, 'limit' => 20)
      matches = @client.list("/v1/builds?#{query}")
      raise 'Multiple Apple builds match the candidate' if matches.size > 1
      matches.first
    end

    def internal_group_id
      groups = @client.list("/v1/apps/#{@app}/betaGroups?limit=200")
      matches = groups.select { |group| group.dig('attributes', 'name') == AppleRelease::ALPHA_INTERNAL_GROUP }
      raise 'Expected exactly one Internal Alpha group with manual distribution' unless matches.size == 1
      group = matches.first
      attributes = group.fetch('attributes')
      unless attributes['isInternalGroup'] == true && attributes['hasAccessToAllBuilds'] == false &&
             attributes['publicLinkEnabled'] != true
        raise 'Expected exactly one Internal Alpha group with manual distribution and no public link'
      end
      if groups.any? { |other| other != group && other.dig('attributes', 'isInternalGroup') == true &&
          other.dig('attributes', 'hasAccessToAllBuilds') != false }
        raise 'A different internal group has automatic access'
      end
      group.fetch('id')
    end

    def preflight
      raise 'Build number already exists. Verify its source and delivery separately before retrying.' if build
      internal_group_id
    end

    def upload_status
      group = internal_group_id
      candidate = build
      if candidate && (candidate.dig('attributes', 'buildAudienceType') != 'INTERNAL_ONLY' ||
          %w[FAILED INVALID].include?(candidate.dig('attributes', 'processingState')) ||
          candidate.dig('attributes', 'expired') == true)
        raise 'Reserved build number exists without a usable internal-only build. Inspect before retrying.'
      end
      {group_id: group, skip_upload: !candidate.nil?}
    end

    def assign(group_id, candidate)
      raise 'Internal Alpha configuration changed after preflight' unless group_id == internal_group_id
      attributes = candidate.fetch('attributes')
      unless attributes['version'] == @build && attributes['processingState'] == 'VALID' &&
             attributes['buildAudienceType'] == 'INTERNAL_ONLY' && attributes['expired'] == false
        raise 'Apple has not confirmed a valid, unexpired internal-only build'
      end

      id = candidate.fetch('id')
      groups = group_ids_with_build(id)
      raise 'Unexpected existing beta group assignment' unless (groups - [group_id]).empty?
      unless groups.include?(group_id)
        @client.post("/v1/builds/#{id}/relationships/betaGroups", data: [{type: 'betaGroups', id: group_id}])
      end
      raise 'Exclusive Internal Alpha assignment could not be confirmed' unless group_ids_with_build(id) == [group_id]

      {version: @version, build: @build, appleBuildID: id, processingState: 'VALID',
       audience: 'INTERNAL_ONLY', group: AppleRelease::ALPHA_INTERNAL_GROUP, groupID: group_id}
    end

    def group_ids_with_build(build_id)
      @client.list("/v1/apps/#{@app}/betaGroups?limit=200").each_with_object([]) do |group, matching|
        id = group.fetch('id')
        members = @client.list("/v1/betaGroups/#{id}/builds?limit=200")
        matching << id if members.any? { |candidate| candidate['id'] == build_id }
      end
    end

    def wait_for_build(deadline: Time.now + 45 * 60)
      loop do
        candidate = build
        case candidate&.dig('attributes', 'processingState')
        when 'VALID' then return candidate
        when 'INVALID', 'FAILED' then raise 'Apple rejected the uploaded build'
        end
        raise 'Upload processing is unresolved. Inspect the existing build before any retry.' if Time.now >= deadline

        sleep 30
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  action, version, build, group = ARGV
  unless /\A\d+\.\d+\.\d+\z/.match?(version) && /\A[1-9]\d{0,3}(?:\.\d{1,2}){0,2}\z/.match?(build)
    abort 'Expected an allocated iOS marketing version and build number'
  end
  delivery = InternalIOSAlpha::Delivery.new(client: AppleRelease::Client.new, version: version, build: build)
  case action
  when 'preflight' then puts delivery.preflight
  when 'upload-status'
    File.open(ENV.fetch('GITHUB_OUTPUT'), 'a') do |file|
      delivery.upload_status.each { |key, value| file.puts("#{key}=#{value}") }
    end
  when 'assign' then puts JSON.generate(delivery.assign(group, delivery.wait_for_build))
  else abort 'Expected preflight, upload-status or assign'
  end
end
