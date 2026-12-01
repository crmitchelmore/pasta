# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../internal-ios-alpha'

class InternalIOSAlphaTest < Minitest::Test
  class Client
    attr_accessor :groups, :builds, :members, :observe_write
    attr_reader :writes

    def initialize
      @groups = [group('inside', 'Internal Alpha', true), group('outside', 'Public Alpha', false)]
      @builds = []
      @members = Hash.new { |hash, key| hash[key] = [] }
      @observe_write = true
      @writes = []
    end

    def group(id, name, internal, automatic = false)
      {'id' => id, 'attributes' => {'name' => name, 'isInternalGroup' => internal, 'hasAccessToAllBuilds' => automatic}}
    end

    def get(path)
      raise "Unexpected GET: #{path}" unless path == '/v1/apps/6759037470'

      {'data' => {'attributes' => {'bundleId' => 'com.pasta.ios'}}}
    end

    def list(path)
      case path
      when %r{\A/v1/apps/6759037470/betaGroups\?} then groups
      when %r{\A/v1/builds\?} then builds
      when %r{\A/v1/betaGroups/(.*)/builds\?} then members[Regexp.last_match(1)]
      else raise "Unexpected list: #{path}"
      end
    end

    def post(path, body)
      @writes << [path, body]
      @members['inside'] << {'id' => 'apple-build'} if observe_write
    end
  end

  def setup
    @client = Client.new
    @delivery = InternalIOSAlpha::Delivery.new(client: @client, version: '1.10.1', build: '1057')
    @candidate = {'id' => 'apple-build', 'attributes' => {
      'version' => '1057', 'processingState' => 'VALID', 'buildAudienceType' => 'INTERNAL_ONLY', 'expired' => false,
    }}
  end

  def test_existing_build_is_a_hard_stop
    @client.builds << @candidate
    assert_raises(RuntimeError) { @delivery.preflight }
    assert_empty @client.writes
  end

  def test_reserved_internal_build_can_be_read_back_without_a_duplicate_upload
    assert_equal({group_id: 'inside', skip_upload: false}, @delivery.upload_status)
    @client.builds << @candidate
    assert_equal({group_id: 'inside', skip_upload: true}, @delivery.upload_status)
    @candidate['attributes']['buildAudienceType'] = 'APP_STORE_ELIGIBLE'
    assert_raises(RuntimeError) { @delivery.upload_status }
    assert_empty @client.writes
  end

  def test_group_selection_rejects_missing_wrong_duplicate_or_automatic_groups
    all = @client.groups
    [[], [all.last], [all.first, all.first], [@client.group('inside', 'Internal Alpha', false)],
     [@client.group('inside', 'Internal Alpha', true, true)],
     all + [@client.group('other', 'Other Internal', true, true)]].each do |groups|
      @client.groups = groups
      assert_raises(RuntimeError) { @delivery.preflight }
    end
    assert_empty @client.writes
  end

  def test_build_state_and_existing_external_assignment_block_every_write
    {'version' => '1058', 'processingState' => 'PROCESSING',
     'buildAudienceType' => 'APP_STORE_ELIGIBLE', 'expired' => true}.each do |key, value|
      candidate = @candidate.merge('attributes' => @candidate['attributes'].merge(key => value))
      assert_raises(RuntimeError) { @delivery.assign('inside', candidate) }
    end
    @client.members['outside'] = [@candidate]
    assert_raises(RuntimeError) { @delivery.assign('inside', @candidate) }
    assert_empty @client.writes
  end

  def test_delivery_only_assigns_internal_group_and_observes_write
    group = @delivery.preflight
    assert_equal 'inside', group
    receipt = @delivery.assign(group, @candidate)
    assert_equal 'INTERNAL_ONLY', receipt[:audience]
    assert_equal 'Internal Alpha', receipt[:group]
    assert_equal [['/v1/builds/apple-build/relationships/betaGroups',
                   {data: [{type: 'betaGroups', id: 'inside'}]}]], @client.writes
    assert_equal receipt, @delivery.assign(group, @candidate)
    assert_equal 1, @client.writes.size
  end

  def test_unobserved_write_and_processing_timeout_do_not_count_as_delivered
    @client.observe_write = false
    assert_raises(RuntimeError) { @delivery.assign('inside', @candidate) }
    assert_raises(RuntimeError) { @delivery.wait_for_build(deadline: Time.now) }
    @client.builds << @candidate.merge('attributes' => @candidate['attributes'].merge('processingState' => 'INVALID'))
    assert_raises(RuntimeError) { @delivery.wait_for_build }
  end
end
