# frozen_string_literal: true

require_relative 'internal-ios-alpha'

module IOSOnlyStable
  SCOPE = 'ios-only'
  SHA = /\A[a-f0-9]{40}\z/
  DIGEST = /\A[a-f0-9]{64}\z/
  UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
  APPROVAL = 'ios-only-approval.json'
  EVIDENCE = 'ios-archive-evidence.json'
  UPLOAD_INTENT = 'ios-signed-upload-intent.json'
  APPROVAL_STEP = 'Record exact owner approval'
  UPLOAD_INTENT_STEP = 'Record signed iOS-only upload intent'
  UPLOAD_STEP = 'Export IPA and upload to App Store Connect'
  SUBMITTED_STATES = %w[WAITING_FOR_REVIEW IN_REVIEW PENDING_DEVELOPER_RELEASE PROCESSING_FOR_DISTRIBUTION PROCESSING_FOR_APP_STORE PENDING_APPLE_RELEASE READY_FOR_SALE READY_FOR_DISTRIBUTION].freeze

  def self.manifest_hash(manifest)
    Digest::SHA256.hexdigest(JSON.pretty_generate(manifest) + "\n")
  end

  def self.build_valid?(build, number, audience)
    attributes = build&.fetch('attributes', nil)
    attributes && attributes.values_at('version', 'processingState', 'buildAudienceType', 'expired') ==
      [number, 'VALID', audience, false] && UUID.match?(build['id'])
  end

  def self.scoped?(manifest)
    manifest['train'] == 'stable' && manifest['publicationScope'] == SCOPE &&
      manifest['distribution'].nil? && manifest['surfaces']&.keys == ['ios']
  end

  class GitHub
    attr_reader :repo, :owner

    def initialize(repo: ENV.fetch('GITHUB_REPOSITORY', 'crmitchelmore/pasta'))
      @repo = repo
      @owner = repo.split('/').first
    end

    def command(*args)
      out, status = Open3.capture2(*args)
      raise "Could not read trusted release evidence via #{args.first}" unless status.success?
      out
    end

    def api(path)
      JSON.parse(command('gh', 'api', "repos/#{repo}/#{path}"))
    end

    def manifest(tag)
      raise 'Invalid allocation tag' unless /\A(?:internal-ios-build|stable-candidate)-[1-9]\d*\z/.match?(tag)
      data = JSON.parse(command('git', 'for-each-ref', '--format=%(contents)', "refs/tags/#{tag}"))
      expected = data.fetch('train') == 'stable' ? 'stable-candidate' : 'internal-ios-build'
      raise 'Manifest/tag mismatch' unless data['schema'] == 1 && data['tag'] == tag &&
        data['ordinal'].is_a?(Integer) && data['ordinal'].between?(1, (2**53)-1) && "#{expected}-#{data['ordinal']}" == tag &&
        SHA.match?(data['source']) && DIGEST.match?(data['dependenciesHash']) &&
        command('git', 'rev-parse', "#{tag}^{commit}").strip == data['source']
      data
    end

    def ledger
      # Include ordinary and internal Alpha because all uploads share one counter.
      tags = command('git', 'tag', '--list', 'stable-candidate-*', 'internal-ios-build-*', 'alpha-build-*').lines.map(&:strip)
      tags.map do |tag|
        next manifest(tag) unless tag.start_with?('alpha-build-')

        row = JSON.parse(command('git', 'for-each-ref', '--format=%(contents)', "refs/tags/#{tag}"))
        raise 'Invalid Alpha ledger entry' unless row['tag'] == tag && row['train'] == 'alpha' &&
          row['ordinal'].is_a?(Integer) && row['ordinal'].between?(1, (2**53)-1) &&
          tag == "alpha-build-#{row['ordinal']}" && command('git', 'rev-parse', "#{tag}^{commit}").strip == row['source']
        row
      end
    end

    def asset(tag, name, optional: false)
      data = draft_releases.find { |release| release['tag_name'] == tag }
      raise 'Missing draft candidate packet' unless data
      match = data.fetch('assets').find { |asset| asset['name'] == name }
      return nil if optional && !match
      raise "Missing #{name}" unless match
      JSON.parse(command('gh', 'api', "repos/#{repo}/releases/assets/#{Integer(match['id'])}", '-H', 'Accept: application/octet-stream'))
    end

    def draft_releases
      JSON.parse(command('gh', 'api', '--paginate', '--slurp', "repos/#{repo}/releases?per_page=100"))
          .flatten.select { |release| release['draft'] == true }
    end

    def draft_approval(tag)
      return nil unless draft_releases.any? { |release| release['tag_name'] == tag }
      asset(tag, APPROVAL, optional: true)
    end

    def write_asset(tag, name, data)
      Dir.mktmpdir('pasta-ios-stable-') do |dir|
        file = File.join(dir, name)
        File.write(file, JSON.pretty_generate(data) + "\n")
        command('gh', 'release', 'upload', tag, file, '--repo', repo)
      end
    end

    def run_jobs(id, attempt, workflow, event, source: nil)
      id, attempt = Integer(id), Integer(attempt)
      run = api("actions/runs/#{id}")
      raise 'Untrusted or unsuccessful GitHub run' unless run.values_at('path', 'event', 'head_branch', 'status', 'conclusion') ==
        [".github/workflows/#{workflow}.yml", event, 'main', 'completed', 'success'] &&
        run['run_attempt'] == attempt && run.dig('head_repository', 'full_name') == repo &&
        (!source || source == run['head_sha'])
      # A re-run can preserve jobs from previous attempts. The run-wide jobs
      # endpoint returns the latest result for unchanged jobs too.
      api("actions/runs/#{id}/jobs?per_page=100").fetch('jobs')
    end

    def success_job(jobs, name, steps = [])
      matches = jobs.select { |job| job['name'] == name }
      job = matches.first
      raise "Unverified GitHub job: #{name}" unless matches.size == 1 && job['conclusion'] == 'success' &&
        steps.all? { |step| job.fetch('steps').any? { |row| row['name'] == step && row['conclusion'] == 'success' } }
      job
    end

    def owner_dispatch?(run_id, workflow)
      return false unless /\A[1-9]\d*\z/.match?(run_id.to_s)
      run = api("actions/runs/#{Integer(run_id)}")
      owner_run?(run, workflow) && %w[in_progress completed].include?(run['status'])
    end

    def owner_run?(run, workflow)
      run.values_at('path','event','head_branch') == [".github/workflows/#{workflow}.yml", 'workflow_dispatch', 'main'] &&
        run.dig('actor','login') == owner && run.dig('head_repository','full_name') == repo &&
        run.dig('triggering_actor','login') == owner
    end

    def approval_verified?(tag, hash, run_id)
      return false unless /\A[1-9]\d*\z/.match?(run_id.to_s)
      run = api("actions/runs/#{Integer(run_id)}")
      return false unless owner_run?(run, 'submit-ios-stable') && run.values_at('status', 'conclusion') == %w[completed success]
      jobs = attempt_jobs(run_id, run.fetch('run_attempt'))
      matches = jobs.select { |row| row['name'] == 'app-store' }
      job = matches.first
      matches.size == 1 && job['conclusion'] == 'success' &&
        job.fetch('steps').any? { |step| step.values_at('name', 'conclusion') == [APPROVAL_STEP, 'success'] } &&
        job_log_payload(job).lines.map(&:strip).include?(IOSOnlyStable.approval_marker(tag, hash))
    end

    def attempt_jobs(id, attempt)
      api("actions/runs/#{Integer(id)}/attempts/#{Integer(attempt)}/jobs?per_page=100").fetch('jobs')
    end

    def verify_ci(manifest)
      ci = manifest.fetch('ci')
      jobs = run_jobs(ci.fetch('id'), ci.fetch('attempt'), 'ci', 'push', source: manifest.fetch('source'))
      success_job(jobs, 'Build & Test', ['Launch smoke test'])
      %w[CI\ gate iOS\ E2E\ (XCUITest) Appcast\ &\ Cloudflare\ config\ contract Detect\ landing\ page\ changes].each do |name|
        success_job(jobs, name)
      end
      browser = jobs.select { |job| job['name'] == 'Landing page e2e (Playwright)' }
      raise 'Missing exact landing CI verdict' unless browser.size == 1 && %w[success skipped].include?(browser.first['conclusion'])
    end

    def verify_alpha_delivery(alpha, run_id, attempt, apple_id)
      run = api("actions/runs/#{Integer(run_id)}")
      raise 'Unexpected Alpha trigger' unless %w[workflow_run workflow_dispatch].include?(run['event'])
      jobs = run_jobs(run_id, attempt, 'alpha-release', run['event'], source: run['event'] == 'workflow_run' ? alpha['source'] : nil)
      success_job(jobs, 'ios / Preflight — iOS E2E (XCUITest)', ['Select Xcode 27.2 for Internal Alpha', 'Run XCUITests'])
      job = success_job(jobs, 'ios / Archive, Export & Upload to TestFlight',
                        ['Verify and prepare signed Internal Alpha export', 'Verify exclusive Internal Alpha delivery'])
      # The existing internal lane emits its signed delivery receipt in the job
      # summary and log. Extract its matching JSON without forwarding raw Apple logs.
      receipts = job_log_payload(job).scan(/^\{\n.*?^\}/m).map do |candidate|
        value = JSON.parse(candidate)
        value if value.is_a?(Hash) && value['audience'] == 'INTERNAL_ONLY' && value['appleBuildID']
      rescue JSON::ParserError
        nil
      end.compact
      receipt = receipts.first || {}
      ios = alpha.fetch('surfaces').fetch('ios')
      raise 'Apple build ID differs from the original signed Alpha delivery' unless receipts.size == 1 &&
        receipt.values_at('source', 'version', 'build', 'appleBuildID', 'processingState', 'audience', 'group') ==
        [alpha['source'], ios['version'], ios['build'], apple_id, 'VALID', 'INTERNAL_ONLY', AppleRelease::ALPHA_INTERNAL_GROUP]
    end

    def job_log_payload(job)
      command('gh', 'api', '--allow-escape-sequences', "repos/#{repo}/actions/jobs/#{Integer(job['id'])}/logs").lines
        .map { |line| line.sub(/\A\d{4}-\d{2}-\d{2}T\S+ /, '') }.join
    end

    def verified_archive_job(intent)
      run_id, attempt = intent.values_at('run', 'attempt').map { |value| Integer(value) }
      run = api("actions/runs/#{run_id}/attempts/#{attempt}")
      raise 'Untrusted original upload attempt' unless owner_run?(run, 'prepare-ios-stable') &&
        run.values_at('run_attempt', 'status') == [attempt, 'completed'] &&
        %w[success failure cancelled timed_out].include?(run['conclusion'])
      jobs = attempt_jobs(run_id, attempt)
      success_job(jobs, 'ios / Preflight — iOS E2E (XCUITest)',
                  ['Select Xcode 27.2 for Internal Alpha', 'Run XCUITests', 'Verify and record native Duo preflight identity'])
      matches = jobs.select { |row| row['name'] == 'ios / Archive, Export & Upload to TestFlight' }
      job = matches.first
      raise 'Missing the original signed archive job' unless matches.size == 1 && job['status'] == 'completed'
      steps = job.fetch('steps')
      required = ['Verify signed iOS-only Stable archive', 'Require every surface gate before TestFlight upload',
                  'Recheck exclusive physical Alpha before uploading a scoped Store archive', UPLOAD_INTENT_STEP]
      raise 'Original upload did not pass its archive and release gates' unless
        required.all? { |name| steps.any? { |step| step.values_at('name', 'conclusion') == [name, 'success'] } } &&
        job_log_payload(job).lines.map(&:strip).include?(IOSOnlyStable.upload_marker(intent))
      job
    end

    def verify_unstarted_upload(intent)
      job = verified_archive_job(intent)
      exports = job.fetch('steps').select { |step| step['name'] == UPLOAD_STEP }
      raise 'GitHub does not prove export was skipped; reconcile the original upload' unless
        exports.size == 1 && exports.first.values_at('status', 'conclusion') == %w[completed skipped]
    end

    def verify_signed_archive_run(intent)
      job = verified_archive_job(intent)
      upload = job.fetch('steps').find { |step| step['name'] == UPLOAD_STEP }
      raise 'The original upload never started' unless upload && %w[success failure cancelled timed_out].include?(upload['conclusion'])
      started = upload['started_at']
      raise 'No original upload start time was recorded' unless started
      Time.iso8601(started)..Time.iso8601(upload['completed_at'] || job.fetch('completed_at'))
    end
  end

  def self.approval_marker(tag, hash)
    "Approved iOS-only Stable candidate #{tag} #{hash}"
  end

  def self.upload_marker(intent)
    "Verified iOS-only Stable upload intent #{manifest_hash(intent)}"
  end

  class Delivery
    def initialize(client:, github:)
      @client, @github = client, github
      pipeline = JSON.parse(File.read('Config/ReleasePipeline.json'))
      @app = AppleRelease.app_record(pipeline, 'stable', 'ios')
      raise 'Expected Pasta iOS app record' unless @client.get("/v1/apps/#{@app}").dig('data', 'attributes', 'bundleId') == 'com.pasta.ios'
    end

    def alpha_review(tag, build_number, apple_id, run_id, attempt, actor, run)
      raise 'Physical review requires the repository owner' unless actor == @github.owner
      alpha = @github.manifest(tag)
      ios = alpha.fetch('surfaces').fetch('ios')
      raise 'Physical review must identify the exact Internal Alpha' unless
        alpha['train'] == 'alpha' && alpha['distribution'] == 'internal-testflight-only' &&
        ios['build'] == build_number && ios['toolchain'] == 'Xcode 27.2' && UUID.match?(apple_id)
      @github.verify_alpha_delivery(alpha, run_id, attempt, apple_id)
      verify_internal(alpha, apple_id)
      {
        'result' => 'passed', 'actor' => actor, 'tag' => tag, 'source' => alpha['source'],
        'version' => ios['version'], 'build' => build_number, 'appleBuildID' => apple_id,
        'ciRun' => run, 'alphaDeliveryRun' => Integer(run_id), 'alphaDeliveryAttempt' => Integer(attempt)
      }
    end

    def verify_version_advance(target, versions = ios_versions)
      raise 'Invalid iOS marketing version' unless /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/.match?(target)
      requested = target.split('.').map { |number| Integer(number, 10) }
      published = versions.select { |row| AppleRelease::Delivery::PUBLISHED_VERSION_STATES.include?(version_state(row)) }
      advance = published.all? do |row|
        current = row.dig('attributes', 'versionString')
        raise 'Unverified published version' unless /\A\d+(?:\.\d+){0,2}\z/.match?(current)
        components = current.split('.').map { |number| Integer(number, 10) }
        (requested <=> components.fill(0, components.length...3)) == 1
      end
      raise 'iOS Stable must advance the published App Store version' unless advance
    end

    def ios_versions
      @client.list("/v1/apps/#{@app}/appStoreVersions?limit=200").select { |row| row.dig('attributes','platform') == 'IOS' }
    end

    def verify_internal(alpha, apple_id)
      item = alpha.fetch('surfaces').fetch('ios')
      beta = InternalIOSAlpha::Delivery.new(client: @client, version: item['version'], build: item['build'])
      group = beta.internal_group_id
      build = beta.build
      raise 'Internal Alpha no longer matches the reviewed build' unless
        IOSOnlyStable.build_valid?(build, item['build'], 'INTERNAL_ONLY') && build['id'] == apple_id &&
        beta.group_ids_with_build(apple_id) == [group] &&
        @client.list("/v1/builds/#{apple_id}/relationships/individualTesters?limit=200").empty? &&
        @client.get("/v1/builds/#{apple_id}/buildBetaDetail").dig('data','attributes','internalBuildState') == 'IN_BETA_TESTING'
    end

    def apple_delivery(candidate)
      AppleRelease::Delivery.new(client: @client, manifest: candidate, surface: 'ios', repo: @github.repo)
    end

    def verify_physical_evidence(candidate)
      raise 'iOS-only Stable candidate required' unless IOSOnlyStable.scoped?(candidate)
      physical = candidate.fetch('physicalReview')
      alpha = @github.manifest(candidate.fetch('selectedAlpha'))
      beta = alpha.fetch('surfaces').fetch('ios')
      raise 'Physical review does not match the selected Internal Alpha' unless
        alpha['train'] == 'alpha' && alpha['distribution'] == 'internal-testflight-only' && beta['toolchain'] == 'Xcode 27.2' &&
        physical.values_at('result', 'actor', 'tag', 'source', 'version', 'build') ==
          ['passed', @github.owner, alpha['tag'], alpha['source'], beta['version'], beta['build']] &&
        UUID.match?(physical['appleBuildID']) && alpha.values_at('source', 'dependenciesHash') == candidate.values_at('source', 'dependenciesHash')
      raise 'Physical approval was not recorded by the owner’s preparation run' unless
        @github.owner_dispatch?(physical['ciRun'], 'prepare-ios-stable')
      @github.verify_ci(candidate)
      @github.verify_alpha_delivery(alpha, physical.fetch('alphaDeliveryRun'), physical.fetch('alphaDeliveryAttempt'), physical['appleBuildID'])
      verify_internal(alpha, physical['appleBuildID'])
      alpha
    end

    def verify_upload_candidate(candidate)
      alpha = verify_physical_evidence(candidate)
      ios = candidate.fetch('surfaces').fetch('ios')
      beta = alpha.fetch('surfaces').fetch('ios')
      ledger = @github.ledger
      raise 'Duplicate or superseded iOS allocation' if ledger.any? do |other|
        other['tag'] != candidate['tag'] && (other.dig('surfaces','ios','build') == ios['build'] ||
          (other['train'] == 'stable' && other['ordinal'] > candidate['ordinal'] && other.dig('surfaces','ios','version') == ios['version']))
      end
      raise 'App Store build must be newer than the reviewed Alpha' unless Integer(ios['build']) > Integer(beta['build'])
      alpha
    end

    def verify_intent(candidate, evidence)
      ios = candidate.fetch('surfaces').fetch('ios')
      raise 'Signed archive evidence does not match the scoped manifest and native preflight' unless
        evidence.values_at('tag', 'manifestHash', 'source', 'version', 'build', 'bundle', 'toolchain', 'sdk', 'device', 'signedArchiveVerified') ==
          [candidate['tag'], IOSOnlyStable.manifest_hash(candidate), candidate['source'], ios['version'], ios['build'], 'com.pasta.ios',
           'Xcode 27.2', '27.2', 'iPhone Duo', true] &&
        ios['toolchain'] == 'Xcode 27.2' && /\A[0-9a-f]{40}\z/.match?(evidence['signedAppCDHash']) &&
        /\A27\.(?:[1-9]\d*)(?:\.\d+)?\z/.match?(evidence['runtime'])
    end

    def verify_store_build(candidate, alpha, apple_id: nil, upload_window: nil)
      ios = candidate.fetch('surfaces').fetch('ios')
      delivery = apple_delivery(candidate)
      build = delivery.build
      raise 'Apple build does not match the separate signed App Store archive' unless
        IOSOnlyStable.build_valid?(build, ios['build'], 'APP_STORE_ELIGIBLE') &&
        (!apple_id || build['id'] == apple_id) && build['id'] != candidate.dig('physicalReview', 'appleBuildID') &&
        no_beta_assignments?(build['id'], alpha)
      if upload_window
        by_id = @client.get("/v1/builds/#{build['id']}").fetch('data')
        uploaded = by_id&.dig('attributes', 'uploadedDate')
        raise 'Apple build ID or original upload window differs' unless
          by_id && by_id['id'] == build['id'] && IOSOnlyStable.build_valid?(by_id, ios['build'], 'APP_STORE_ELIGIBLE') &&
          uploaded && uploaded == build.dig('attributes', 'uploadedDate') && upload_window.cover?(Time.iso8601(uploaded))
      end
      [delivery, build]
    end

    def record_upload_intent(candidate, intent, run, attempt)
      verify_intent(candidate, intent)
      raise 'Archive was not produced by this release attempt' unless intent.values_at('run', 'attempt') == [Integer(run), Integer(attempt)]
      @github.write_asset(candidate.fetch('tag'), UPLOAD_INTENT, intent)
      puts IOSOnlyStable.upload_marker(intent)
    end

    def replacement_proof(candidate)
      verify_physical_evidence(candidate)
      tag = candidate.fetch('tag')
      raise 'A receipt or approval already exists for this candidate' if
        @github.asset(tag, EVIDENCE, optional: true) || @github.draft_approval(tag)
      intent = @github.asset(tag, UPLOAD_INTENT)
      verify_intent(candidate, intent)
      @github.verify_unstarted_upload(intent)
      raise 'App Store Connect already has this build; recover its receipt' if apple_delivery(candidate).build
      {'tag'=>tag, 'manifestHash'=>IOSOnlyStable.manifest_hash(candidate),
       'intentHash'=>IOSOnlyStable.manifest_hash(intent), 'run'=>intent.fetch('run'), 'attempt'=>intent.fetch('attempt')}
    end

    def archive_receipt(candidate, expected_apple_id: nil, current_attempt: nil)
      tag = candidate.fetch('tag')
      alpha = verify_upload_candidate(candidate)
      intent = @github.asset(tag, UPLOAD_INTENT)
      verify_intent(candidate, intent)
      if current_attempt
        raise 'Archive intent belongs to a different upload attempt' unless intent.values_at('run', 'attempt') == current_attempt
      else
        raise 'Recovery requires an exact Apple build UUID' unless UUID.match?(expected_apple_id)
        window = @github.verify_signed_archive_run(intent)
      end
      _, build = verify_store_build(candidate, alpha, apple_id: expected_apple_id, upload_window: window)
      receipt = intent.merge('appleBuildID' => build.fetch('id'))
      prior = @github.asset(tag, EVIDENCE, optional: true)
      raise 'Existing evidence differs from the original archive and Apple build' if prior && prior != receipt
      @github.write_asset(tag, EVIDENCE, receipt) unless prior
      puts "Verified iOS-only Stable archive receipt #{receipt.fetch('manifestHash')}"
    end

    def exact_evidence(candidate)
      alpha = verify_upload_candidate(candidate)
      tag = candidate.fetch('tag')
      intent = @github.asset(tag, UPLOAD_INTENT)
      evidence = @github.asset(tag, EVIDENCE)
      verify_intent(candidate, intent)
      apple_id = evidence['appleBuildID']
      raise 'Archive receipt differs from the signed upload intent' unless UUID.match?(apple_id) && evidence == intent.merge('appleBuildID' => apple_id)
      window = @github.verify_signed_archive_run(intent)
      verify_store_build(candidate, alpha, apple_id: apple_id, upload_window: window)
    end

    def no_beta_assignments?(id, alpha)
      item = alpha.fetch('surfaces').fetch('ios')
      lookup = InternalIOSAlpha::Delivery.new(client: @client, version: item['version'], build: item['build'])
      lookup.group_ids_with_build(id).empty? &&
        @client.list("/v1/builds/#{id}/relationships/individualTesters?limit=200").empty?
    end

    def review_slot(candidate, build)
      target = candidate.dig('surfaces', 'ios', 'version')
      versions = ios_versions
      matching = versions.select { |row| row.dig('attributes','versionString') == target }
      raise 'Multiple iOS versions match the frozen candidate' if matching.size > 1
      version = matching.first
      state = version_state(version)
      version_id = version&.fetch('id')
      linked = @client.get("/v1/appStoreVersions/#{version_id}/build").dig('data','id') if version_id
      raise 'Review slot belongs to another Apple build' if linked && linked != build['id']
      if SUBMITTED_STATES.include?(state)
        raise 'Could not verify exact submitted Apple build' unless linked == build['id']
        return :submitted
      end
      raise 'App Store version is not editable' if version && state != 'PREPARE_FOR_SUBMISSION'
      verify_version_advance(target, versions)
      blockers = versions.reject { |row| row == version || AppleRelease::Delivery::PUBLISHED_VERSION_STATES.include?(version_state(row)) }
      raise 'Another iOS version occupies the review slot' unless blockers.empty?

      reviews = @client.list("/v1/apps/#{@app}/reviewSubmissions?limit=200").select { |review| review.dig('attributes','platform') == 'IOS' }
      ready = reviews.count { |review| review.dig('attributes','state') == 'READY_FOR_REVIEW' }
      raise 'Multiple iOS drafts occupy the review slot' if ready > 1
      reviews.each do |review|
        review_state = review.dig('attributes','state')
        if %w[UNRESOLVED_ISSUES COMPLETE].include?(review_state)
          next unless linked && review_items(review).include?(version_id)
          raise 'Apple already reviewed this exact build'
        end
        raise 'Another iOS review is active' unless review_state == 'READY_FOR_REVIEW'
        items = review_items(review)
        raise 'Existing draft contains another submission item' unless items.empty? || (version_id && items == [version_id])
      end
      :editable
    end

    def version_state(version)
      version&.dig('attributes','appVersionState') || version&.dig('attributes','appStoreState')
    end

    def review_items(review)
      @client.list("/v1/reviewSubmissions/#{review.fetch('id')}/items").map { |item| item.dig('relationships','appStoreVersion','data','id') }
    end

    def approval_matches?(candidate, approval)
      approval && approval.values_at('actor', 'tag', 'manifestHash', 'publicationScope') ==
        [@github.owner, candidate['tag'], IOSOnlyStable.manifest_hash(candidate), SCOPE] &&
        @github.approval_verified?(candidate['tag'], approval['manifestHash'], approval['run'])
    end

    def newest_approved
      scoped = @github.ledger.select { |candidate| IOSOnlyStable.scoped?(candidate) }
      scoped.sort_by { |candidate| -candidate['ordinal'] }.find do |candidate|
        approval_matches?(candidate, @github.draft_approval(candidate['tag']))
      end
    end

    def approve(candidate, actor, hash, run)
      raise 'Owner approval does not match the frozen manifest' unless actor == @github.owner && hash == IOSOnlyStable.manifest_hash(candidate) &&
        @github.owner_dispatch?(run, 'submit-ios-stable')
      _, build = exact_evidence(candidate)
      review_slot(candidate, build)
      prior = @github.draft_approval(candidate['tag'])
      return if approval_matches?(candidate, prior)
      approval = {'actor'=>actor, 'tag'=>candidate['tag'], 'manifestHash'=>hash, 'publicationScope'=>SCOPE, 'run'=>run}
      raise 'A different approval is already recorded' if prior && prior != approval
      @github.write_asset(candidate['tag'], APPROVAL, approval) unless prior
      puts IOSOnlyStable.approval_marker(candidate['tag'], hash)
    end

    def prepare(candidate, output)
      raise 'Missing iOS-only owner approval' unless approval_matches?(candidate, @github.draft_approval(candidate['tag']))
      _, build = exact_evidence(candidate)
      review_slot(candidate, build)
      item = candidate.fetch('surfaces').fetch('ios')
      File.open(output, 'a') do |file|
        file.puts("review_candidate=#{JSON.generate(app: @app, version: item['version'], build: item['build'])}")
        file.puts("tag=#{candidate['tag']}")
      end
    end

    def submit_or_verify(candidate)
      raise 'Missing iOS-only owner approval' unless approval_matches?(candidate, @github.draft_approval(candidate['tag']))
      delivery, build = exact_evidence(candidate)
      if review_slot(candidate, build) == :editable
        delivery.submit(expected_scoped_build: build) { review_slot(candidate, build) == :editable }
      end
      raise 'Apple did not read back the exact submitted build' unless review_slot(candidate, build) == :submitted
      delivery.observe_publication
    end
  end
end

if $PROGRAM_NAME == __FILE__
  command, *arguments = ARGV
  github = IOSOnlyStable::GitHub.new
  client = AppleRelease::Client.new
  route = IOSOnlyStable::Delivery.new(client: client, github: github)
  case command
  when 'physical-review'
    tag, build, apple_id, delivery_run, attempt, ios_version, output = arguments
    route.verify_version_advance(ios_version)
    evidence = route.alpha_review(tag, build, apple_id, delivery_run, attempt, ENV.fetch('GITHUB_ACTOR'), ENV.fetch('GITHUB_RUN_ID'))
    File.write(output, JSON.pretty_generate(evidence) + "\n")
  when 'upload-preflight'
    candidate = JSON.parse(File.read(arguments.fetch(0)))
    raise 'Upload is not the frozen iOS-only candidate' unless github.manifest(candidate.fetch('tag')) == candidate
    raise 'An original upload intent already exists; use the receipt-only workflow' if
      github.asset(candidate.fetch('tag'), IOSOnlyStable::UPLOAD_INTENT, optional: true)
    route.verify_upload_candidate(candidate)
    raise 'The scoped build already exists at Apple; use the receipt-only workflow' if route.apple_delivery(candidate).build
  when 'upload-intent'
    path, evidence_path = arguments
    candidate = JSON.parse(File.read(path))
    raise 'Archive is not the frozen iOS-only candidate' unless IOSOnlyStable.scoped?(candidate) && github.manifest(candidate.fetch('tag')) == candidate
    route.record_upload_intent(candidate, JSON.parse(File.read(evidence_path)), ENV.fetch('GITHUB_RUN_ID'), ENV.fetch('GITHUB_RUN_ATTEMPT'))
  when 'archive-receipt'
    candidate = JSON.parse(File.read(arguments.fetch(0)))
    raise 'Archive is not the frozen iOS-only candidate' unless github.manifest(candidate.fetch('tag')) == candidate
    route.archive_receipt(candidate, current_attempt: %w[GITHUB_RUN_ID GITHUB_RUN_ATTEMPT].map { |name| Integer(ENV.fetch(name)) })
  when 'recover-upload-receipt'
    tag, apple_id = arguments
    raise 'Receipt recovery requires the owner’s dispatch' unless ENV.fetch('GITHUB_ACTOR') == github.owner &&
      github.owner_dispatch?(ENV.fetch('GITHUB_RUN_ID'), 'recover-ios-stable-upload')
    route.archive_receipt(github.manifest(tag), expected_apple_id: apple_id)
  when 'verify-unstarted-replacement'
    tag, output = arguments
    raise 'Replacement requires the owner’s preparation dispatch' unless ENV.fetch('GITHUB_ACTOR') == github.owner &&
      github.owner_dispatch?(ENV.fetch('GITHUB_RUN_ID'), 'prepare-ios-stable')
    proof = route.replacement_proof(github.manifest(tag))
    File.write(output, JSON.pretty_generate(proof) + "\n")
  when 'approve'
    tag, hash = arguments
    route.approve(github.manifest(tag), ENV.fetch('GITHUB_ACTOR'), hash, ENV.fetch('GITHUB_RUN_ID'))
  when 'prepare-review'
    candidate = route.newest_approved
    route.prepare(candidate, ENV.fetch('GITHUB_OUTPUT')) if candidate
  when 'submit-or-verify'
    route.submit_or_verify(github.manifest(arguments.fetch(0)))
  else
    abort 'Unknown iOS-only Stable operation'
  end
end
