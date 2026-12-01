// Reuse the same exact-source surface checks as the existing release worker.
import { execFileSync } from 'node:child_process';
import { verifyManifestPublication } from './ci-verify-landing-deploy.mjs';

const [sha] = process.argv.slice(2);
if (!/^[a-f0-9]{40}$/.test(sha)) throw new Error('Expected the full candidate source SHA');
const owner = 'crmitchelmore';
const repo = 'pasta';
const api = (path, args = []) => execFileSync('gh', ['api', path, ...args], {encoding: 'utf8'});
const github = {
  rest: {actions: {
    async listWorkflowRuns({workflow_id, head_sha, branch, per_page}) {
      const query = new URLSearchParams({head_sha, branch, per_page});
      return {data: JSON.parse(api(`repos/${owner}/${repo}/actions/workflows/${workflow_id}/runs?${query}`))};
    },
  }},
  async paginate(_, {run_id}) {
    const pages = JSON.parse(api(`repos/${owner}/${repo}/actions/runs/${run_id}/jobs?filter=latest&per_page=100`, ['--paginate', '--slurp']));
    return pages.flatMap(page => page.jobs);
  },
};
await verifyManifestPublication({github, owner, repo, sha});
