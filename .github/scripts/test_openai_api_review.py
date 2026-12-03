import importlib.util
import json
import os
from pathlib import Path
import re
from types import SimpleNamespace
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('review', Path(__file__).with_name('openai-api-review.py'))
r = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r)


def pr(sha='abc', **updates):
    result = {'state':'open', 'draft':False, 'base':{'ref':'main','repo':{'full_name':'owner/repo'}},
              'head':{'sha':sha,'repo':{'full_name':'owner/repo'}}, 'author_association':'OWNER'}
    result.update(updates)
    return result


class WorkflowTests(unittest.TestCase):
    def test_event_gate_and_permissions(self):
        workflows = Path(__file__).resolve().parents[1] / 'workflows'
        self.assertFalse((workflows / 'openai-api-review.yml').exists())
        review = (workflows / 'openai-api-review-opt-in.yml').read_text()
        checks = (workflows / 'openai-api-review-tests.yml').read_text()
        self.assertNotRegex(review, r'(?m)^  (push|pull_request):')
        self.assertRegex(review, r'(?m)^permissions: \{\}$')
        self.assertIn('    permissions:\n      contents: read\n      pull-requests: write\n', review)
        self.assertEqual(review.count('secrets.OPENAI_REVIEW_API_KEY'), 1)
        self.assertIn('    steps:\n', review.split('  review:\n', 1)[1])
        self.assertIn('OPENAI_API_REVIEW_ENABLED: ${{ vars.OPENAI_API_REVIEW_ENABLED }}',
                      review)
        self.assertNotIn('    env:', review.split('    steps:\n', 1)[0])
        self.assertRegex(checks, r'(?m)^permissions: \{\}$')
        self.assertEqual(re.findall(r'(?m)^      (\S+: (?:read|write))$', checks),
                         ['contents: read'])
        self.assertNotRegex(checks, r'(?m)\b(secrets\.|github\.token|pull_request_target:)')
        self.assertIn('persist-credentials: false', checks)

        # Execute the checked-in job expression using its common Python subset.
        # The fixtures use lower-case strings and native booleans for comparisons.
        condition = re.search(r'(?m)^    if: >-\n((?:^      .*\n)+)', review)[1]
        expression = ' '.join(condition.split()).replace('&&', ' and ').replace('||', ' or ')
        evaluate = compile(expression, '<review job if>', 'eval')
        repository = 'owner/repo'
        pull_request = SimpleNamespace(
            draft=False, head=SimpleNamespace(repo=SimpleNamespace(full_name=repository)),
            author_association='OWNER',
        )
        for switch in ('', 'false', 'true'):
            for event, ref, enabled in (
                ('push', 'refs/heads/main', False),
                ('pull_request', 'refs/pull/1/merge', False),
                ('pull_request_target', 'refs/heads/main', True),
                ('workflow_dispatch', 'refs/heads/main', True),
                ('workflow_dispatch', 'refs/heads/feature', False),
            ):
                with self.subTest(switch=switch, event=event, ref=ref):
                    github = SimpleNamespace(event_name=event, ref=ref, repository=repository,
                                             event=SimpleNamespace(pull_request=pull_request))
                    variables = SimpleNamespace(OPENAI_API_REVIEW_ENABLED=switch)
                    fetch_diff = unittest.mock.Mock()
                    obtain_key = unittest.mock.Mock()
                    paid_api = unittest.mock.Mock()
                    scheduled = eval(evaluate, {'__builtins__': {}}, {
                        'vars': variables, 'github': github, 'false': False,
                        'fromJSON': json.loads, 'contains': lambda values, item: item in values,
                    })
                    if scheduled:
                        paid_api(obtain_key(), fetch_diff())
                    expected = int(switch == 'true' and enabled)
                    self.assertEqual((fetch_diff.call_count, obtain_key.call_count, paid_api.call_count),
                                     (expected, expected, expected))


class ReviewTests(unittest.TestCase):
    def test_disabled_script_never_reads_credentials_or_requests_a_diff(self):
        for value in (None, 'false', 'unexpected'):
            with self.subTest(value=value), patch.dict(os.environ, {}, clear=True):
                if value is not None:
                    os.environ['OPENAI_API_REVIEW_ENABLED'] = value
                with patch.object(os.environ, 'get', wraps=os.environ.get) as env, \
                     patch.object(r, 'github') as github, patch.object(r, 'pages') as pages, \
                     patch.object(r, 'request') as request:
                    r.main()
                    env.assert_called_once_with('OPENAI_API_REVIEW_ENABLED', '')
                    github.assert_not_called()
                    pages.assert_not_called()
                    request.assert_not_called()

    def test_untrusted_automatic_pr_rejected(self):
        self.assertFalse(r.eligible(pr(author_association='CONTRIBUTOR')))
        self.assertFalse(r.eligible(pr(head={'sha':'abc','repo':{'full_name':'fork/repo'}})))
        self.assertFalse(r.eligible(pr(head={'sha':'abc','repo':None})))
        self.assertTrue(r.eligible(pr(head={'sha':'abc','repo':None}), manual=True))
        self.assertFalse(r.eligible(pr(draft=True), manual=True))

    def test_sensitive_binary_and_oversized_patches_omitted(self):
        files = [{'filename':'.env','patch':'+TOKEN=secret'},
                 {'filename':'x.py','patch':'+key="sk-'+'a'*40+'"'},
                 {'filename':'x.png'}, {'filename':'big.txt','patch':'a'*(r.MAX_PATCH_CHARS+1)},
                 {'filename':'ok.py','patch':'+return 0'}]
        selected, omitted = r.safe_patch(files)
        self.assertEqual([x['path'] for x in selected], ['ok.py'])
        self.assertEqual(len(omitted), 4)

    def test_duplicate_does_not_call_openai(self):
        with patch.dict(os.environ, {'OPENAI_API_REVIEW_ENABLED':'true', 'PR_NUMBER':'1'}), patch.object(r, 'github', return_value=pr()), \
             patch.object(r, 'pages', return_value=[{'body':r.MARKER+'abc -->','user':{'login':'github-actions[bot]'}}]), \
             patch.object(r, 'request') as api:
            r.main()
            api.assert_not_called()

    def test_incomplete_response_not_clean_review(self):
        with self.assertRaises(RuntimeError):
            r.parse_response({'status':'incomplete','output':[]})

    def test_stale_result_not_posted(self):
        response = {'status':'completed','output':[{'type':'message','content':[{'type':'output_text','text':'{"findings":[]}'}]}]}
        with patch.dict(os.environ, {'OPENAI_API_REVIEW_ENABLED':'true', 'PR_NUMBER':'1','OPENAI_REVIEW_API_KEY':'test'}), \
             patch.object(r,'github',side_effect=[pr('abc'),pr('def')]) as gh, \
             patch.object(r,'pages',side_effect=[[],[{'filename':'x.py','patch':'+return 1'}]]), \
             patch.object(r,'request',return_value=response):
            r.main()
            self.assertEqual(gh.call_count,2)

    def test_model_output_cannot_inject_image_or_mention(self):
        body=r.render({'findings':[{'priority':'P1','path':'x.py','detail':'![x](https://bad) @all <img>'}]},
                      [{'path':'x.py'}],[],'abc',{})
        self.assertNotIn('![x]',body)
        self.assertNotIn('@all',body)
        self.assertNotIn('<img>',body)
        with self.assertRaises(RuntimeError):
            r.render({'findings':[{'priority':'P1','path':'other','detail':'bug'}]},[{'path':'x.py'}],[],'abc',{})


if __name__=='__main__':
    unittest.main()
