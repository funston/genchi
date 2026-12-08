"""Run: python3 -m unittest   (no tokens, no network: it builds a demo in a temp folder, never touching your data)"""
import json, os, tempfile, threading, unittest, urllib.error, urllib.request

import demo
_tmp = tempfile.TemporaryDirectory()
demo.DEMO = os.path.realpath(_tmp.name)
demo.build(seed=1)  # first: it points config at demo/

import collect, config, serve  # noqa: E402


class Config(unittest.TestCase):
    def test_objects_merge_and_lists_replace(self):
        self.assertEqual(config.merge({'a': {'x': 1, 'y': 2}, 'l': [1]}, {'a': {'y': 3}, 'l': [2]}), {'a': {'x': 1, 'y': 3}, 'l': [2]})

    def test_typos_and_wrong_types_are_errors(self):
        for bad in ({'windw_days': 3}, {'window_days': '3'}, {'window_days': True}, {'github': {'orgg': 'x'}}, {'people': []}):
            with self.assertRaises(ValueError, msg=bad):
                config.merge({'window_days': 30, 'github': {'org': ''}, 'people': {}}, bad)

    def test_people_are_free_form_and_notes_are_ignored(self):
        self.assertEqual(config.merge({'people': {}}, {'people': {'Ann': ['ann1']}, '_note': 'hi'}), {'people': {'Ann': ['ann1']}})


class Collect(unittest.TestCase):
    def test_claim(self):
        self.assertEqual(collect.claim_of('> caveat\n\n## Summary\nDoes **X**.\n\nMore.\n\n## Test plan\nran it'), ('Does X.', 'ran it'))
        self.assertEqual(collect.claim_of(''), ('', ''))

    def test_issue_ids_are_only_this_workspaces(self):
        self.assertEqual(collect.issue_re(None).findall('TRK-12 UTF-8 SHA-256 trk-3'), ['TRK-12', 'trk-3'])

    def test_aliases(self):
        self.assertEqual(collect.load_people()('Keith-Moon'), 'Keith Moon')
        self.assertEqual(collect.load_people()('stranger'), 'stranger')


class Demo(unittest.TestCase):
    def test_every_kind_of_ask_and_every_source(self):
        with open(os.path.join(config.HOME, 'data.json')) as f:
            d = json.load(f)
        self.assertEqual({a[0] for a in d['asks']}, {'pr', 'linear', 'slack', 'commit'})
        self.assertEqual(d['sources'], ['github', 'linear', 'slack'])
        self.assertTrue(d['prs'] and d['issues'] and d['msgs'] and d['traces'])
        self.assertLessEqual({a[1] for a in d['asks']}, set(demo.settings()[0]))


class Server(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.s = serve.Server('127.0.0.1', 0)
        cls.url = f'http://127.0.0.1:{cls.s.server_address[1]}'
        serve.H.log_message = lambda *a: None
        threading.Thread(target=cls.s.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.s.shutdown(); cls.s.server_close()

    def call(self, path, method='GET', body=None, ctype='application/json'):
        req = urllib.request.Request(self.url + path, body and json.dumps(body).encode(), {'Content-Type': ctype}, method=method)
        try:
            with urllib.request.urlopen(req) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            with e:
                return e.code, e.read()

    def test_serves_the_board_and_nothing_else(self):
        for p in ('/', '/data.json', '/milestones.json', '/verdicts.json'):
            self.assertEqual(self.call(p)[0], 200, p)
        for p in ('/config.json', '/.env', '/genchi.db', '/demo/genchi.db', '/../config.py', '/%2e%2e/config.py', '//etc/passwd'):
            self.assertEqual(self.call(p)[0], 404, p)

    def test_a_stale_milestone_save_is_refused(self):
        self.assertEqual(self.call('/milestones.json', 'PUT', {'rev': -1, 'milestones': []})[0], 409)

    def test_a_verdict_needs_evidence_and_json(self):
        v = dict(key='a#1', ref='a#1', sha='', verdict='verified', by='Kate Bush', evidence='played it back')
        self.assertEqual(self.call('/verdicts.json', 'POST', {**v, 'evidence': ' '})[0], 400)
        self.assertEqual(self.call('/verdicts.json', 'POST', v, 'text/plain')[0], 404)
        self.assertEqual(self.call('/verdicts.json', 'POST', v)[0], 200)


if __name__ == '__main__':
    unittest.main()
