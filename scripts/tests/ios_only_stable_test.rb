# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../ios-only-stable'

class IOSOnlyStableTest < Minitest::Test
  SOURCE = 'a' * 40
  BETA_ID = '11111111-2222-3333-4444-555555555555'
  STORE_ID = '22222222-3333-4444-5555-666666666666'
  OWNER = 'fixture-owner'
  STORE_VERSION = '1.10.1'

  class GitHubFixture
    attr_reader :repo, :owner, :alpha, :candidate, :assets, :events, :allocations
    def initialize
      @owner = OWNER
      @repo = "#{@owner}/pasta"
      beta = {'version'=>STORE_VERSION, 'build'=>'1060', 'toolchain'=>'Xcode 27.2'}
      @alpha = {'train'=>'alpha', 'tag'=>'internal-ios-build-59', 'ordinal'=>59, 'source'=>SOURCE,
                'distribution'=>'internal-testflight-only', 'dependenciesHash'=>'b'*64, 'surfaces'=>{'ios'=>beta}}
      store = beta.merge('build'=>'1061', 'notes'=>'Frozen notes', 'storeNotes'=>'Frozen notes')
      %w[notes storeNotes].each { |name| store["#{name}Hash"] = Digest::SHA256.hexdigest(store.fetch(name)) }
      @candidate = {'train'=>'stable', 'tag'=>'stable-candidate-4', 'ordinal'=>4, 'source'=>SOURCE,
                    'publicationScope'=>'ios-only', 'selectedAlpha'=>alpha['tag'], 'dependenciesHash'=>alpha['dependenciesHash'],
                    'physicalReview'=>{'result'=>'passed', 'actor'=>OWNER, 'tag'=>alpha['tag'], 'source'=>SOURCE,
                                       'version'=>STORE_VERSION, 'build'=>'1060', 'appleBuildID'=>BETA_ID,
                                       'alphaDeliveryRun'=>42, 'alphaDeliveryAttempt'=>1, 'ciRun'=>'56'},
                    'surfaces'=>{'ios'=>store}}
      @allocations = [@alpha, @candidate]
      @assets = {IOSOnlyStable::EVIDENCE=>{'manifestHash'=>IOSOnlyStable.manifest_hash(@candidate), 'source'=>SOURCE,
                 'version'=>STORE_VERSION, 'build'=>'1061', 'bundle'=>'com.pasta.ios', 'toolchain'=>'Xcode 27.2',
                 'sdk'=>'27.2', 'device'=>'iPhone Duo', 'runtime'=>'27.2', 'signedArchiveVerified'=>true,
                 'appleBuildID'=>STORE_ID, 'run'=>88, 'attempt'=>1}}
      @events=[]
    end
    def manifest(tag); @allocations.find { |row| row['tag'] == tag } || raise('unexpected tag'); end
    def ledger; @allocations; end
    def owner_dispatch?(run, workflow)
      [[ '56', 'prepare-ios-stable' ], [ '55', 'submit-ios-stable' ]].include?([run, workflow])
    end
    def verify_ci(candidate); raise 'foreign source' unless candidate['source'] == SOURCE; end
    def verify_alpha_delivery(alpha, run, attempt, build_id)
      raise 'not the original Alpha' unless [alpha['tag'], run, attempt, build_id] == ['internal-ios-build-59', 42, 1, BETA_ID]
    end
    def verify_signed_archive_run(evidence)
      raise 'untrusted signed archive' unless evidence.values_at('run','attempt') == [88, 1]
    end
    def asset(tag, name); raise 'unexpected asset location' unless tag == @candidate['tag']; @assets.fetch(name); end
    def draft_approval(tag); raise 'unexpected approval location' unless tag == @candidate['tag']; @assets[IOSOnlyStable::APPROVAL]; end
    def write_asset(tag, name, data)
      raise 'unexpected GitHub mutation' unless tag == @candidate['tag'] && name == IOSOnlyStable::APPROVAL
      raise 'duplicate approval' if @assets.key?(name)
      @events << [:approve, tag]
      @assets[name] = JSON.parse(JSON.generate(data))
    end
  end

  class AppleFixture
    attr_reader :requests, :writes, :version, :store, :beta
    attr_accessor :attached_id, :post_readback_id, :store_group
    def initialize
      @requests, @writes, @items = [], [], []
      @published = {'id'=>'public', 'attributes'=>{'platform'=>'IOS','versionString'=>'1.10','appStoreState'=>'READY_FOR_SALE'}}
      @version = {'id'=>'version','attributes'=>{'platform'=>'IOS','versionString'=>STORE_VERSION,'appStoreState'=>'PREPARE_FOR_SUBMISSION'}}
      @beta = build(BETA_ID, '1060', 'INTERNAL_ONLY')
      @store = build(STORE_ID, '1061', 'APP_STORE_ELIGIBLE')
    end
    def build(id, number, audience)
      {'id'=>id, 'attributes'=>{'version'=>number,'processingState'=>'VALID','buildAudienceType'=>audience,'expired'=>false}}
    end
    def get(path)
      @requests << [:get,path]
      data = case path
             when '/v1/apps/6759037470' then {'attributes'=>{'bundleId'=>'com.pasta.ios'}}
             when '/v1/appStoreVersions/version/build'
               observed = @version.dig('attributes', 'appStoreState') == 'WAITING_FOR_REVIEW' && @post_readback_id || @attached_id
               {'id'=>observed,'attributes'=>{'version'=>'1061'}} if observed
             when "/v1/builds/#{BETA_ID}/buildBetaDetail" then {'attributes'=>{'internalBuildState'=>'IN_BETA_TESTING'}}
             when '/v1/reviewSubmissions/review' then @review
             else raise "Unexpected GET #{path}"
             end
      {'data'=>data}
    end
    def list(path)
      @requests << [:list,path]
      case path
      when /\A\/v1\/builds\?/
        query = URI.decode_www_form(URI.parse(path).query).to_h
        raise 'wrong Apple tuple' unless query['filter[app]'] == '6759037470' && query['filter[preReleaseVersion.version]'] == STORE_VERSION
        [query['filter[version]'] == '1060' ? @beta : @store]
      when '/v1/apps/6759037470/betaGroups?limit=200'
        [{'id'=>'internal','attributes'=>{'name'=>'Internal Alpha','isInternalGroup'=>true,'hasAccessToAllBuilds'=>false}},
         {'id'=>'other','attributes'=>{'name'=>'Public Alpha','isInternalGroup'=>false}}]
      when '/v1/betaGroups/internal/builds?limit=200' then [@beta]
      when '/v1/betaGroups/other/builds?limit=200' then @store_group ? [@store] : []
      when /\A\/v1\/builds\/[^\/]+\/relationships\/individualTesters\?limit=200\z/ then []
      when '/v1/apps/6759037470/appStoreVersions?limit=200' then [@published, @version]
      when '/v1/apps/6759037470/reviewSubmissions?limit=200' then [@review].compact
      when '/v1/reviewSubmissions/review/items' then @items
      when '/v1/appStoreVersions/version/appStoreVersionLocalizations' then [{'id'=>'en','attributes'=>{'locale'=>'en-GB'}}]
      else raise "Unexpected list #{path}"
      end
    end
    def post(path, body)
      @writes << [:post,path,body]
      case path
      when '/v1/reviewSubmissions'
        @review = {'id'=>'review','attributes'=>{'state'=>'READY_FOR_REVIEW','platform'=>'IOS'}}
        {'data'=>@review}
      when '/v1/reviewSubmissionItems'
        @items << {'relationships'=>{'appStoreVersion'=>{'data'=>{'id'=>'version'}}}}
        {'data'=>{}}
      else raise "Unexpected POST #{path}"
      end
    end
    def patch(path, body)
      @writes << [:patch,path,body]
      case path
      when '/v1/appStoreVersions/version'
        raise 'Lost AFTER_APPROVAL guard' unless body.dig(:data,:attributes,:releaseType) == 'AFTER_APPROVAL'
        @attached_id = body.dig(:data,:relationships,:build,:data,:id)
      when '/v1/reviewSubmissions/review'
        raise 'Missing submit flag' unless body.dig(:data,:attributes,:submitted)
        @review['attributes']['state'] = 'WAITING_FOR_REVIEW'
        @version['attributes']['appStoreState'] = 'WAITING_FOR_REVIEW'
      when '/v1/appStoreVersionLocalizations/en'
        raise 'Notes changed' unless body.dig(:data,:attributes,:whatsNew) == 'Frozen notes'
      else raise "Unexpected PATCH #{path}"
      end
      {'data'=>{}}
    end
  end

  class ApprovedAppleDelivery < AppleRelease::Delivery
    # The fixture stores the owner's real-format approval in memory.
    attr_writer :approval
    def owner_approved?
      @approval && @approval.values_at('actor','manifestHash','publicationScope') ==
        [OWNER, IOSOnlyStable.manifest_hash(@manifest), 'ios-only']
    end
    def direct_release_published?
      raise 'Unexpected direct Mac publication dependency'
    end
    def distribute(*)
      raise 'Unexpected public Alpha side effect'
    end
  end

  class Route < IOSOnlyStable::Delivery
    def apple_delivery(candidate)
      delivery = ApprovedAppleDelivery.new(client:@client, manifest:candidate, surface:'ios', repo:@github.repo)
      delivery.approval = @github.draft_approval(candidate['tag'])
      delivery
    end
  end

  def setup
    @github, @apple = GitHubFixture.new, AppleFixture.new
    @route = Route.new(client:@apple, github:@github)
    @candidate = @github.candidate
  end

  def approve
    @route.approve(@candidate, OWNER, IOSOnlyStable.manifest_hash(@candidate), '55')
  end

  def test_manual_and_scheduled_jobs_racing_under_shared_lock_submit_once
    # Model Actions scheduling. YAML fixtures assert that all actual entry
    # points use this job-level group through final readback.
    approve
    lock = Mutex.new
    barrier = Queue.new
    tasks = [:manual, :schedule].map do |entry|
      Thread.new do
        barrier.pop
        lock.synchronize do
          if entry == :manual
            approve
          end
          chosen = entry == :manual ? @candidate : @route.newest_approved
          raise 'Approved candidate disappeared' unless chosen
          @route.submit_or_verify(chosen)
        end
      end
    end
    2.times { barrier << true }
    tasks.each(&:value)
    assert_equal STORE_ID, @apple.attached_id
    assert_equal 1, @apple.writes.count { |verb,path,_| verb == :patch && path == '/v1/reviewSubmissions/review' }
    assert_equal [[:approve, @candidate['tag']]], @github.events
    assert_equal ['/v1/appStoreVersions/version','/v1/appStoreVersionLocalizations/en',
                  '/v1/reviewSubmissions','/v1/reviewSubmissionItems','/v1/reviewSubmissions/review'], @apple.writes.map { |_,path,_| path }
    refute @apple.requests.any? { |_,path| path.match?(/betaAppReview|betaBuildLocalizations|MAC_OS/) }
  end

  def test_other_attached_build_means_zero_writes_for_manual_and_reconcile
    approve
    @apple.attached_id = 'other'
    assert_raises(RuntimeError) { @route.submit_or_verify(@candidate) }
    assert_raises(RuntimeError) { approve }
    assert_empty @apple.writes
  end

  def test_submitted_version_with_wrong_apple_id_fails_exact_readback
    approve
    @apple.post_readback_id = 'other'
    error = assert_raises(RuntimeError) { @route.submit_or_verify(@candidate) }
    assert_match(/another Apple build/, error.message)
    before = @apple.writes.size
    assert_raises(RuntimeError) { @route.submit_or_verify(@candidate) }
    assert_equal before, @apple.writes.size
  end

  def test_rejects_changed_evidence_and_public_beta_assignments
    approve
    receipt = @github.assets[IOSOnlyStable::EVIDENCE]
    {
      'appleBuildID'=>BETA_ID, 'manifestHash'=>'e'*64, 'runtime'=>'27.0',
      'device'=>'iPhone 17', 'sdk'=>'27.1', 'build'=>'1060', 'run'=>89, 'signedArchiveVerified'=>false
    }.each do |key, wrong|
      original = receipt[key]
      receipt[key] = wrong
      assert_raises(RuntimeError) { @route.submit_or_verify(@candidate) }
      receipt[key] = original
    end
    @apple.store['attributes']['buildAudienceType'] = 'INTERNAL_ONLY'
    assert_raises(RuntimeError) { @route.submit_or_verify(@candidate) }
    @apple.store['attributes']['buildAudienceType'] = 'APP_STORE_ELIGIBLE'
    @apple.store_group = true
    assert_raises(RuntimeError) { @route.submit_or_verify(@candidate) }
    assert_empty @apple.writes
  end

  def test_declines_wrong_owner_manifest_and_superseded_allocation
    assert_raises(RuntimeError) { @route.approve(@candidate,'other',IOSOnlyStable.manifest_hash(@candidate),'55') }
    assert_raises(RuntimeError) { @route.approve(@candidate,OWNER,'e'*64,'55') }
    assert_raises(RuntimeError) { @route.approve(@candidate,OWNER,IOSOnlyStable.manifest_hash(@candidate),'54') }
    newer = Marshal.load(Marshal.dump(@candidate))
    newer['ordinal'] = 5
    newer['tag'] = 'stable-candidate-5'
    newer['surfaces']['ios']['build'] = '1062'
    @github.allocations << newer
    assert_raises(RuntimeError) { approve }
    assert_empty @apple.writes
    assert_empty @github.events
  end

  def test_changed_physical_build_does_not_unlock_submission
    @candidate['physicalReview']['build'] = '1059'
    assert_raises(RuntimeError) { approve }
    assert_empty @apple.writes
  end
end

class IOSOnlyStableWorkflowTest < Minitest::Test
  require 'yaml'

  def workflow(name)
    YAML.safe_load(File.read(File.join('.github', 'workflows', name)))
  end

  def test_all_submission_entry_points_serialize_through_the_readback
    name = 'pasta-ios-app-store-review'
    coupled = workflow('publish-stable.yml').fetch('jobs').fetch('submit-apple')
    legacy_reconcile = workflow('reconcile-apple-releases.yml').fetch('jobs').fetch('observe')
    scoped = workflow('submit-ios-stable.yml')
    scoped_job = scoped.fetch('jobs').fetch('app-store')
    assert_includes((scoped['on'] || scoped[true]).keys, 'schedule')
    [coupled, legacy_reconcile, scoped_job].each do |job|
      assert_equal({'group'=>name,'queue'=>'max','cancel-in-progress'=>false}, job.fetch('concurrency'))
    end
    assert_equal 'publish', coupled['needs']
    refute scoped_job.key?('needs')
    steps = scoped_job.fetch('steps')
    sequence = steps.map { |step| step.dig('with','require') || step['run']&.split&.last }.compact
    assert_operator sequence.index('preflight'), :<, sequence.index('"$TAG"')
    assert_operator sequence.index('"$TAG"'), :<, sequence.index('submitted')
    actions = steps.map { |step| step['uses'] }.compact
    assert_equal 3, actions.length
    refute_match(/wrangler|homebrew|appcast|reconcile-apple-releases|betaAppReview|publish-alpha/, JSON.generate(scoped))
    prepare = workflow('prepare-ios-stable.yml')
    assert_equal %w[prepare ios], prepare.fetch('jobs').keys
    ios = prepare['jobs'].fetch('ios')
    assert_equal 'prepare', ios['needs']
    assert_equal true, ios.dig('with','ios_only_stable')
    assert_equal './.github/workflows/release-ios.yml', ios['uses']
  end

  class ReceiptFixture < IOSOnlyStable::GitHub
    attr_accessor :receipt
    def api(_path); {'event'=>'workflow_run'}; end
    def run_jobs(id, attempt, workflow, event, source:)
      raise 'wrong proof' unless [id,attempt,workflow,event,source] == [42,1,'alpha-release','workflow_run',IOSOnlyStableTest::SOURCE]
      [{}]
    end
    def success_job(*); {'id'=>51}; end
    def command(*)
      ["2026-12-03T19:27:33.4350140Z An unrelated line\n", *JSON.pretty_generate(receipt).lines.map { |line|
        "2026-12-03T19:27:33.4350140Z #{line}"
      }].join
    end
  end

  def test_release_job_receipt_binds_exact_apple_id_source_and_build
    alpha = IOSOnlyStableTest::GitHubFixture.new.alpha
    client = ReceiptFixture.new
    client.receipt = {'source'=>alpha['source'], 'version'=>'1.10.1', 'build'=>'1060',
                      'appleBuildID'=>IOSOnlyStableTest::BETA_ID, 'processingState'=>'VALID',
                      'audience'=>'INTERNAL_ONLY', 'group'=>'Internal Alpha'}
    client.verify_alpha_delivery(alpha, 42, 1, IOSOnlyStableTest::BETA_ID)
    client.receipt['appleBuildID'] = IOSOnlyStableTest::STORE_ID
    assert_raises(RuntimeError) { client.verify_alpha_delivery(alpha, 42, 1, IOSOnlyStableTest::BETA_ID) }
  end
end
