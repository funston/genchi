#!/usr/bin/env python3
"""Genchi recorder: poll the GitHub org, Linear and Slack into genchi.db, then write data.json for board.html.

Usage:  ./collect.py [--days 30] [--only github,linear,slack]
Env:    GITHUB_TOKEN, LINEAR_API_KEY, SLACK_BOT_TOKEN, from the environment or .env (a source with no token is skipped)
Config: config.json (see config.default.json and README.md)

Events are append-only: re-running inserts only what is new (unique on source + source_id).
"""
import hashlib, argparse, collections, datetime as dt, json, os, re, sqlite3, sys, time
import urllib.error, urllib.parse, urllib.request

from config import CFG, HOME, load_env

ORG, WEB, API = CFG['github']['org'], CFG['github']['web'].rstrip('/'), CFG['github']['api'].rstrip('/')
GRAPHQL = API.removesuffix('/v3') + '/graphql'  # GitHub Enterprise: REST is <host>/api/v3, GraphQL is <host>/api/graphql
DB = os.path.join(HOME, 'genchi.db')
AGENT_RE = re.compile('|'.join(CFG['agents']['text']) or r'(?!)', re.I)
AGENT_NAME_RE = re.compile('|'.join(map(re.escape, CFG['agents']['names'])) or r'(?!)', re.I)
_issue_re = None


def issue_re(db):
    """Matches this workspace's Linear issue ids (ENG-123). Keys come from config, else Linear, else the issues already seen.
    Never a bare [A-Z]+-[0-9]+, which would also match UTF-8 and SHA-256."""
    global _issue_re
    if _issue_re is None:
        keys = list(CFG['linear']['team_keys'])
        if not keys and os.environ.get('LINEAR_API_KEY'):
            keys = [t['key'] for t in linear('{teams(first:250){nodes{key}}}')['teams']['nodes']]
        if not keys:
            keys = {r[0].rsplit('-', 1)[0] for r in db.execute("select distinct ref from events where kind = 'issue_created'")}
        _issue_re = re.compile(r'\b(?:' + '|'.join(sorted(map(re.escape, keys))) + r')-\d+\b' if keys else r'(?!)', re.I)
    return _issue_re


SCHEMA = '''create table if not exists events(
  id integer primary key, source text, source_id text, ts text, kind text,
  actor text, actor_type text, ref text, payload text, unique(source, source_id))'''


def log(*a): print(*a, file=sys.stderr, flush=True)


def http(req):
    for attempt in range(6):
        try:
            with urllib.request.urlopen(req, timeout=90) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code in (403, 429, 502, 503, 504) and attempt < 5:
                wait = int(e.headers.get('Retry-After') or 5 * 2 ** attempt)
                log(f'  http {e.code}, retry in {wait}s'); time.sleep(wait); continue
            raise


def put(db, source, sid, ts, kind, actor, atype, ref, **payload):
    db.execute('insert or ignore into events(source,source_id,ts,kind,actor,actor_type,ref,payload)'
               ' values(?,?,?,?,?,?,?,?)', (source, sid, ts, kind, actor, atype, ref, json.dumps(payload)))


# ---------------------------------------------------------------- GitHub
def gh(query, **v):
    req = urllib.request.Request(GRAPHQL,
                                 json.dumps({'query': query, 'variables': v}).encode(),
                                 {'Authorization': 'bearer ' + os.environ['GITHUB_TOKEN'],
                                  'Content-Type': 'application/json'})
    r = http(req)
    if r.get('errors'):
        raise RuntimeError(r['errors'][0].get('message'))
    return r['data']


def gh_actor(a, text=''):
    if not a:
        return 'ghost', 'unknown'
    login = a['login']
    if a.get('__typename') == 'Bot' or login.endswith('[bot]'):
        return login, 'agent' if AGENT_NAME_RE.search(login) else 'bot'
    return login, 'agent' if AGENT_RE.search(text or '') else 'human'


REPOS = '''query($org:String!,$after:String){owner:repositoryOwner(login:$org){repositories(first:100,after:$after,
 ownerAffiliations:OWNER,orderBy:{field:PUSHED_AT,direction:DESC}){pageInfo{hasNextPage endCursor}
 nodes{name pushedAt isArchived defaultBranchRef{name}}}}}'''

PRS = '''query($owner:String!,$name:String!,$after:String){repository(owner:$owner,name:$name){
 pullRequests(first:25,after:$after,orderBy:{field:UPDATED_AT,direction:DESC}){pageInfo{hasNextPage endCursor}
 nodes{number title url body createdAt updatedAt mergedAt closedAt state additions deletions changedFiles headRefName
  author{login __typename} mergedBy{login __typename}
  reviews(first:50){nodes{id author{login __typename} state submittedAt body}}
  comments(first:50){nodes{id author{login __typename} createdAt body}}
  commits(last:50){nodes{commit{oid message committedDate author{user{login __typename}} statusCheckRollup{state}}}}}}}}'''

HIST = '''query($owner:String!,$name:String!,$since:GitTimestamp!,$after:String){repository(owner:$owner,name:$name){
 defaultBranchRef{name target{... on Commit{history(first:100,since:$since,after:$after){pageInfo{hasNextPage endCursor}
 nodes{oid message committedDate author{user{login __typename}} associatedPullRequests(first:1){totalCount}}}}}}}}'''


def collect_github(db, since):
    if not ORG:
        sys.exit('set github.org in config.json: the GitHub organization (or user) to watch')
    repos, after = [], None
    while True:
        page = (gh(REPOS, org=ORG, after=after)['owner'] or sys.exit(f'GitHub has no organization or user called {ORG!r}'))['repositories']
        fresh = [r for r in page['nodes'] if r['pushedAt'] >= since and not r['isArchived']]
        repos += fresh
        if len(fresh) < len(page['nodes']) or not page['pageInfo']['hasNextPage']:
            break  # ordered by push date: the first stale repo means the rest are stale too
        after = page['pageInfo']['endCursor']
    log(f'github: {len(repos)} repos pushed since {since[:10]}')
    for repo in repos:
        name = repo['name']
        try:
            n_pr = collect_prs(db, name, since)
            n_c = collect_history(db, name, since)
            n_b = collect_branches(db, name, since)
            db.commit()
            log(f'  {name}: {n_pr} PRs, {n_c} default-branch commits, {n_b} other-branch commits')
        except Exception as e:  # one broken repo must not stop the rest
            log(f'  {name}: SKIPPED ({e})')


PROOF_RE = re.compile(r'\b(tests?|tested|testing|test plan|verif\w*|validat\w*|evidence|proof|checks?|checked)\b', re.I)


def claim_of(body):
    """(claim, proof) from a PR body: what it says it does, and its test/verification section ('' if it has none).
    ponytail: reads markdown headings only; an LLM can extract a real claim when bodies have no structure."""
    body = re.sub(r'(?s)<!--.*?-->', '', body or '').replace('\r', '')
    body = re.sub(r'(?im)^\s*(co-authored-by:.*|.*generated with \[?claude code.*)$', '', body)
    body = re.sub(r'(?m)^\s*>.*$', '', body)  # blockquotes are caveats and banners, not the claim
    sections, head, fence = [['', []]], None, False
    for line in body.split('\n'):
        if line.lstrip().startswith('```'):
            fence = not fence
        head = None if fence else re.match(r'\s*(?:#{1,6}\s+(.+?)|\*\*([^*]{2,60})\*\*:?)\s*$', line)
        if head:
            sections.append([(head[1] or head[2]).strip(), []])
        else:
            sections[-1][1].append(line)
    sections = [(h, '\n'.join(t).strip()) for h, t in sections]
    proof = '\n\n'.join(t for h, t in sections if t and PROOF_RE.search(h))
    claim = next((t for h, t in sections if t and not PROOF_RE.search(h)), '')
    cut = lambda t, n: t if len(t) <= n else t[:n].rsplit(' ', 1)[0] + ' …'
    plain = lambda t: t.replace('**', '')
    return cut(plain(claim.split('\n\n')[0]), 600), cut(plain(proof), 1000)


def collect_prs(db, repo, since):
    n, after = 0, None
    while True:
        page = gh(PRS, owner=ORG, name=repo, after=after)['repository']['pullRequests']
        for pr in page['nodes']:
            if pr['updatedAt'] < since:
                return n
            n += 1
            ref = f'{repo}#{pr["number"]}'
            commits = [c['commit'] for c in pr['commits']['nodes']]
            fingerprint = pr['body'] + '\n'.join(c['message'] for c in commits)
            author, atype = gh_actor(pr['author'], fingerprint)
            linear = sorted({m.upper() for m in issue_re(db).findall(f'{pr["title"]} {pr["headRefName"]} {pr["body"]}')})
            put(db, 'github', ref + ':opened', pr['createdAt'], 'pr_opened', author, atype, ref,
                title=pr['title'], url=pr['url'], additions=pr['additions'], deletions=pr['deletions'],
                files=pr['changedFiles'], branch=pr['headRefName'], linear=linear)
            claim, proof = claim_of(pr['body'])  # a snapshot: an edited body is a new row
            put(db, 'github', f'{ref}:body:{hashlib.sha1((claim + proof).encode()).hexdigest()[:12]}', pr['updatedAt'], 'pr_body',
                author, atype, ref, claim=claim, proof=proof)
            if pr['mergedAt']:
                who, wtype = gh_actor(pr['mergedBy'])
                put(db, 'github', ref + ':merged', pr['mergedAt'], 'pr_merged', who, wtype, ref)
            elif pr['closedAt']:
                put(db, 'github', ref + ':closed', pr['closedAt'], 'pr_closed', author, atype, ref)
            for r in pr['reviews']['nodes']:
                who, wtype = gh_actor(r['author'], r['body'])
                put(db, 'github', r['id'], r['submittedAt'], 'review', who, wtype, ref,
                    state=r['state'], body_len=len(r['body'] or ''))
            for c in pr['comments']['nodes']:
                who, wtype = gh_actor(c['author'], c['body'])
                put(db, 'github', c['id'], c['createdAt'], 'pr_comment', who, wtype, ref,
                    body_len=len(c['body'] or ''))
            for c in commits:
                who, wtype = gh_actor(c['author']['user'], c['message'])
                put(db, 'github', c['oid'], c['committedDate'], 'commit', who, wtype, ref,
                    message=c['message'].split('\n')[0][:200])
            if commits:
                head = commits[-1]
                state = (head['statusCheckRollup'] or {}).get('state') or 'NONE'
                put(db, 'github', f'{ref}:check:{head["oid"]}:{state}', head['committedDate'], 'checks',
                    'ci', 'system', ref, state=state, sha=head['oid'])
        if not page['pageInfo']['hasNextPage']:
            return n
        after = page['pageInfo']['endCursor']


def collect_history(db, repo, since):
    n, after = 0, None
    while True:
        branch = gh(HIST, owner=ORG, name=repo, since=since, after=after)['repository']['defaultBranchRef']
        if not branch:
            return n
        hist = branch['target']['history']
        for c in hist['nodes']:
            n += 1
            if c['associatedPullRequests']['totalCount']:
                continue  # came in through a PR; collected there
            who, wtype = gh_actor(c['author']['user'], c['message'])
            put(db, 'github', c['oid'], c['committedDate'], 'direct_commit', who, wtype,
                f'{repo}@{branch["name"]}', message=c['message'].split('\n')[0][:200])
        if not hist['pageInfo']['hasNextPage']:
            return n
        after = hist['pageInfo']['endCursor']


BRANCHES = """query($owner:String!,$name:String!,$after:String){repository(owner:$owner,name:$name){
 defaultBranchRef{name}
 refs(refPrefix:"refs/heads/",first:50,after:$after,orderBy:{field:TAG_COMMIT_DATE,direction:DESC}){pageInfo{hasNextPage endCursor}
 nodes{name target{... on Commit{committedDate}}}}}}"""


def gh_rest(path):
    req = urllib.request.Request(API + '/' + path,
                                 headers={'Authorization': 'bearer ' + os.environ['GITHUB_TOKEN'],
                                          'Accept': 'application/vnd.github+json'})
    return http(req)


def collect_branches(db, repo, since):
    """Commits on active non-default branches that are not on the default branch (work not yet in a PR or merged)."""
    n, after, default = 0, None, None
    while True:
        r = gh(BRANCHES, owner=ORG, name=repo, after=after)['repository']
        default = (r['defaultBranchRef'] or {}).get('name')
        refs = r['refs']
        for b in refs['nodes']:
            date = (b['target'] or {}).get('committedDate') or ''
            if date < since:
                return n  # ordered by tip date: the rest are older
            if b['name'] == default or not default:
                continue
            try:
                cmp = gh_rest(f'repos/{ORG}/{repo}/compare/{urllib.parse.quote(default)}...{urllib.parse.quote(b["name"], safe="")}')
            except urllib.error.HTTPError as e:  # e.g. branch with unrelated history
                log(f'    {repo}@{b["name"]}: compare failed ({e.code}), skipped'); continue
            for c in cmp.get('commits', []):  # commits on the branch, not on default
                ts = c['commit']['committer']['date']
                if ts < since:
                    continue
                n += 1
                who, wtype = gh_actor({'login': (c.get('author') or {}).get('login') or c['commit']['author']['name'],
                                       '__typename': (c.get('author') or {}).get('type', 'User')}, c['commit']['message'])
                put(db, 'github', c['sha'], ts, 'branch_commit', who, wtype, f'{repo}@{b["name"]}',
                    message=c['commit']['message'].split('\n')[0][:200])
        if not refs['pageInfo']['hasNextPage']:
            return n
        after = refs['pageInfo']['endCursor']


# ---------------------------------------------------------------- Linear
LIN = '''query($since:DateTimeOrDuration!,$after:String){issues(first:25,after:$after,
 filter:{updatedAt:{gte:$since}}){pageInfo{hasNextPage endCursor}
 nodes{id identifier title url createdAt updatedAt state{name type} project{name}
  creator{name} assignee{name} botActor{name}
  history(first:40){nodes{id createdAt fromState{name type} toState{name type} actor{name} botActor{name}}}
  comments(first:40){nodes{id createdAt body user{name} botActor{name}}}}}}'''


def lin_actor(user, bot, text=''):
    if bot:
        return bot['name'], 'agent' if AGENT_NAME_RE.search(bot['name']) else 'bot'
    if not user:
        return 'unknown', 'unknown'
    return user['name'], 'agent' if AGENT_RE.search(text or '') else 'human'


def linear(query, **v):
    r = http(urllib.request.Request('https://api.linear.app/graphql', json.dumps({'query': query, 'variables': v}).encode(),
                                    {'Authorization': os.environ['LINEAR_API_KEY'], 'Content-Type': 'application/json'}))
    if r.get('errors'):
        raise RuntimeError(r['errors'][0].get('message'))
    return r['data']


LIN_PROGRESS = '''{ projects(first:50){nodes{name progress targetDate url
  projectMilestones(first:20){nodes{name progress targetDate}}}} }'''


def collect_linear_progress():
    """Current % done of each Linear project and project milestone -> linear_progress.json (a milestone measure)."""
    out = {}
    for p in linear(LIN_PROGRESS)['projects']['nodes']:  # Linear: project progress is 0..1, milestone progress is 0..100
        out[p['name']] = dict(pct=round(100 * p['progress'], 1), due=p['targetDate'], url=p['url'])
        for m in p['projectMilestones']['nodes']:
            out[f"{p['name']} / {m['name']}"] = dict(pct=round(m['progress'], 1), due=m['targetDate'], url=p['url'])
    with open(os.path.join(HOME, 'linear_progress.json'), 'w') as f:
        json.dump(out, f)


def collect_linear(db, since):
    collect_linear_progress()
    n, after = 0, None
    while True:
        page = linear(LIN, since=since, after=after)['issues']
        for i in page['nodes']:
            n += 1
            ref = i['identifier']
            who, wtype = lin_actor(i['creator'], i['botActor'])
            put(db, 'linear', i['id'] + ':created', i['createdAt'], 'issue_created', who, wtype, ref,
                title=i['title'], url=i['url'], project=(i['project'] or {}).get('name'),
                assignee=(i['assignee'] or {}).get('name'))
            # current state as a snapshot event: new state => new row, so it stays append-only
            put(db, 'linear', f'{i["id"]}:state:{i["state"]["name"]}', i['updatedAt'], 'issue_state_seen',
                'linear', 'system', ref, state=i['state']['name'], type=i['state']['type'])
            for h in i['history']['nodes']:
                if not h['toState']:
                    continue
                who, wtype = lin_actor(h['actor'], h['botActor'])
                put(db, 'linear', h['id'], h['createdAt'], 'issue_state', who, wtype, ref,
                    frm=(h['fromState'] or {}).get('name'), to=h['toState']['name'], type=h['toState']['type'])
            for c in i['comments']['nodes']:
                who, wtype = lin_actor(c['user'], c['botActor'], c['body'])
                put(db, 'linear', c['id'], c['createdAt'], 'issue_comment', who, wtype, ref,
                    body_len=len(c['body'] or ''))
        db.commit()
        if not page['pageInfo']['hasNextPage']:
            break
        after = page['pageInfo']['endCursor']
    log(f'linear: {n} issues updated since {since[:10]}')


# ---------------------------------------------------------------- Slack (public channels the bot is in)
def slack(method, **params):
    url = f'https://slack.com/api/{method}?' + urllib.parse.urlencode(params)
    r = http(urllib.request.Request(url, headers={'Authorization': 'Bearer ' + os.environ['SLACK_BOT_TOKEN']}))
    if not r.get('ok'):
        raise RuntimeError(f'{method}: {r.get("error")}')
    return r


def slack_pages(method, key, **params):
    cursor = None
    while True:
        r = slack(method, limit=200, **params, **({'cursor': cursor} if cursor else {}))
        yield from r[key]
        cursor = r.get('response_metadata', {}).get('next_cursor')
        if not cursor:
            return


def collect_slack(db, since):
    users = {u['id']: (u.get('real_name') or u['name'], u.get('is_bot')) for u in slack_pages('users.list', 'members')}
    with open(os.path.join(HOME, 'slack_meta.json'), 'w') as f:  # resolves <@U..> mentions and permalinks at export
        json.dump(dict(url=slack('auth.test').get('url', ''), users={k: v[0] for k, v in users.items()}), f)
    oldest = str(dt.datetime.fromisoformat(since.replace('Z', '+00:00')).timestamp())
    channels = list(slack_pages('conversations.list', 'channels', types='public_channel', exclude_archived='true'))
    skipped = []
    for ch in channels:
        n = 0
        try:  # a user token reads any public channel; a bot token only the ones it was invited to
            history = list(slack_pages('conversations.history', 'messages', channel=ch['id'], oldest=oldest))
        except RuntimeError as e:
            if 'not_in_channel' not in str(e):
                raise
            skipped.append(ch['name']); continue
        for m in history:
            msgs = [m]
            if m.get('reply_count'):
                msgs += [x for x in slack_pages('conversations.replies', 'messages', channel=ch['id'], ts=m['ts'])
                         if x['ts'] != m['ts']]
            for x in msgs:
                n += 1
                if x.get('bot_id') or x.get('subtype') == 'bot_message':
                    who = x.get('username') or (x.get('bot_profile') or {}).get('name') or x.get('bot_id')
                    wtype = 'agent' if AGENT_NAME_RE.search(who or '') else 'bot'
                else:
                    who, is_bot = users.get(x.get('user'), (x.get('user'), False))
                    wtype = 'bot' if is_bot else 'human'
                ts = dt.datetime.fromtimestamp(float(x['ts']), dt.timezone.utc).isoformat().replace('+00:00', 'Z')
                put(db, 'slack', f'{ch["id"]}:{x["ts"]}', ts, 'message', who, wtype, '#' + ch['name'],
                    text=x.get('text', ''), thread=x.get('thread_ts'), linear=sorted(
                        {t.upper() for t in issue_re(db).findall(x.get('text', ''))}))
        db.commit()
        log(f'  #{ch["name"]}: {n} messages')
    if skipped:
        log(f'slack: {len(skipped)} public channels not readable with this token '
            f'(a bot token needs an invite; a user token reads all): {", ".join(skipped[:20])}')


# ---------------------------------------------------------------- asks: decisions waiting on a person
ASK_DAYS, W = CFG['ask_days'], CFG['attention']  # a Slack mention older than this has stopped asking


def build_asks(db, prs, issues, commit_list, active, who):
    """Everything currently waiting on a person's attention. The board matches them to milestones.
    One row per (person, item): [src, person, verb, ref, title, url, since, rel, flags, repo, linear project, sha]."""
    now = dt.datetime.now(dt.timezone.utc)
    cutoff = (now - dt.timedelta(days=ASK_DAYS)).isoformat()[:19] + 'Z'
    asks = []
    def add(src, person, verb, ref, title, url, since, rel, flags=(), repo=None, lproj=None, sha=None):
        if person and person != 'ghost' and not re.search(r'bot\b|\[bot\]', person, re.I):  # bots are not people
            asks.append([src, person, verb, ref, title, url, since, rel, list(flags), repo, lproj, sha])

    peers = collections.defaultdict(set)  # repo -> people who committed to it in the window
    for c in commit_list:
        peers[c[1]].add(c[2])
    for p in prs.values():
        if p['merged'] or p['closed'] or p['repo'] not in active:
            continue
        flags = (['checks failing'] if p['checks'] == 'FAILURE' else []) + (['agent wrote it'] if p['author_type'] == 'agent' else [])
        add('pr', p['author_person'], 'verify' if p['author_type'] == 'agent' else 'land', p['ref'], p['title'], p['url'],
            p['opened'], W['own_pr'], flags, p['repo'], sha=p.get('sha'))
        if not p['first_review']:
            for q in peers[p['repo']] - {p['author_person']}:
                add('pr', q, 'review', p['ref'], p['title'], p['url'], p['opened'], W['peer_pr'], flags, p['repo'], sha=p.get('sha'))
    for i in issues.values():
        if i.get('assignee') and i['type'] in ('started', 'unstarted'):
            add('linear', who(i['assignee']), 'move or close' if i['type'] == 'started' else 'start or drop', i['ref'], i['title'],
                i['url'], i.get('updated') or i['created'], W['issue_started'] if i['type'] == 'started' else W['issue_unstarted'], [], i.get('project'), i.get('linear_project'))

    # agent commits pushed straight to the default branch: nothing ever asked anyone to check them, so the
    # person whose agent pushed them gets one ask per repo covering the last ASK_DAYS
    pushed = collections.defaultdict(list)
    for ts, actor, ref, sha in db.execute("select ts, actor, ref, source_id from events where kind='direct_commit' and actor_type='agent' "
                                     "and ts >= ? order by ts", (cutoff,)):
        repo, branch = ref.split('@', 1)
        if repo in active:
            pushed[(who(actor), repo, branch)].append((ts, sha))
    latest = {v['key']: v for v in load_json('verdicts.json').get('verdicts', [])}  # the last verdict on each item wins
    for (person, repo, branch), cs in pushed.items():
        v = latest.get(f'{repo}@{branch}:{person}', {})
        shas = [sha for _, sha in cs]
        if v.get('verdict') == 'verified' and v.get('sha') in shas:  # verified up to here: only newer commits still ask
            cs = cs[shas.index(v['sha']) + 1:]
        if not cs:
            continue
        n, tss = len(cs), [ts for ts, _ in cs]
        add('commit', person, 'verify', f'{repo}@{branch}', f'{n} agent commit{"s" * (n > 1)} pushed to {branch} with no PR',
            f'{WEB}/{ORG}/{repo}/commits/{branch}', tss[0], W['agent_commits'], ['agent wrote it', 'no PR', f'{n} commit{"s" * (n > 1)}'], repo, sha=cs[-1][1])

    meta = load_json('slack_meta.json')
    users = meta.get('users', {})
    said = collections.defaultdict(list)  # (person, channel) -> when they posted
    rows = db.execute("select source_id, ts, actor, actor_type, ref, payload from events "
                      "where source='slack' and kind='message' and ts >= ? order by ts", (cutoff,)).fetchall()
    for sid, ts, actor, atype, ref, payload in rows:
        said[(who(actor), ref)].append(ts)
    for sid, ts, actor, atype, ref, payload in rows:
        if atype != 'human':
            continue
        text = json.loads(payload).get('text', '')
        for uid in set(re.findall(r'<@(U[A-Z0-9]+)>', text)):
            person = who(users.get(uid, ''))
            # ponytail: "answered" = posted in that channel since; per-thread replies would be exact
            if not person or person == who(actor) or any(t > ts for t in said[(person, ref)]):
                continue
            ch, mts = sid.split(':')
            body = re.sub(r'<@(U[A-Z0-9]+)>', lambda m: '@' + users.get(m[1], m[1]), text)
            add('slack', person, 'answer', ref, f'{who(actor)}: {body[:160]}',
                f"{meta.get('url', '')}archives/{ch}/p{mts.replace('.', '')}" if meta.get('url') else '', ts, W['slack_mention'], [], None)
    return asks


# ---------------------------------------------------------------- export for board.html
def build_traces(db, prs, asks, who):
    """The life of each PR and Linear issue someone is being asked about, across all sources, oldest first:
    {ref: [[ts, source, actor, actor type, text, url]]}."""
    want = {a[3] for a in asks if a[0] in ('pr', 'linear')}
    feeds = collections.defaultdict(set)  # ref of an event -> the traces it belongs to
    for ref in want:
        feeds[ref].add(ref)
        if ref in prs:
            # the issues its title names, else the first it mentions: a body can name a dozen
            named = [k for k in prs[ref]['linear'] if k in prs[ref]['title'].upper()] or prs[ref]['linear'][:1]
            for k in named:
                feeds[k].add(ref)
    for pr in prs.values():  # an issue's trace includes the PRs whose titles name it
        for k in pr['linear']:
            if k in want and k in pr['title'].upper():
                feeds[pr['ref']].add(k)
    out = collections.defaultdict(list)
    for sid, src, ts, kind, actor, atype, ref, payload in db.execute(
            'select source_id, source, ts, kind, actor, actor_type, ref, payload from events order by ts, id'):
        p, url = json.loads(payload), ''
        refs = feeds.get(ref, ())
        if kind == 'message':
            names = set(p.get('linear', [])) | {f'{r}#{n}' for r, n in GH_LINK_RE.findall(p['text']) if n}
            refs = set().union(*(feeds.get(n, ()) for n in names)) if atype != 'bot' else ()
            text = f'in {ref}: {p["text"][:200]}'
        elif kind == 'commit':
            text, url = f'commit {sid[:7]}: {p["message"]}', f'{WEB}/{ORG}/{ref.split("#")[0]}/commit/{sid}'
        elif kind == 'checks':
            if p['state'] in ('NONE', 'PENDING', 'EXPECTED'):
                continue
            text = f'CI {"passed" if p["state"] == "SUCCESS" else "failed"} on {p["sha"][:7]}'
        elif kind == 'review':
            text = f'review on {ref}: {p["state"].lower().replace("_", " ")}' + ('' if p.get('body_len') else ', no text')
        elif kind == 'pr_comment':
            text = f'commented on {ref}'
        elif kind == 'issue_comment':
            text = f'commented on {ref}'
        elif kind in ('pr_opened', 'issue_created'):
            text, url = f'{ref} {"opened" if kind == "pr_opened" else "created"}: {p["title"]}', p['url']
        elif kind == 'issue_state':
            text = f'{ref}: {p.get("frm") or "—"} → {p["to"]}'
        elif kind in ('pr_merged', 'pr_closed'):
            text = f'{ref} {kind[3:]}'
        else:
            continue
        for r in refs:
            out[r].append([ts, src, who(actor), atype, text, url])
    return {r: ev[-60:] for r, ev in out.items()}  # ponytail: newest 60 events; page it if traces get longer


def load_json(name):
    path = os.path.join(HOME, name)
    return json.load(open(path)) if os.path.exists(path) else {}


def load_projects():
    """config projects -> (repo->Linear project, channel->Linear project, [(keyword, Linear project)])."""
    cfg = CFG['projects']
    repo2p = {r: p for p, v in cfg.items() for r in v.get('repos', [])}
    chan2p = {'#' + c.lstrip('#'): p for p, v in cfg.items() for c in v.get('channels', [])}
    keywords = [(w, p) for p, v in cfg.items() for w in v.get('keywords', [])]
    return repo2p, chan2p, keywords


def load_people():
    """config people -> a function from any alias to the person. Unlisted names are themselves."""
    alias = {a.lower(): p for p, names in CFG['people'].items() for a in [p, *names]}
    return lambda name: alias.get((name or '').lower(), name)


GH_LINK_RE = re.compile(re.escape(WEB.split('//')[-1] + '/' + ORG) + r'/([\w.-]+)(?:/pull/(\d+))?', re.I)


ACTIVE_DAYS = CFG['active_days']  # a repo is shown only if it has a commit on any branch this recent


def export(db, since, active_since):
    # All rows, not just the window: a PR or issue created before `since` but active inside it
    # needs its creation event for title and project. The window is applied to what is shown.
    rows = db.execute('select source,ts,kind,actor,actor_type,ref,payload from events order by ts').fetchall()
    repo2p, chan2p, keywords = load_projects()
    who = load_people()
    acts = collections.defaultdict(collections.Counter)  # person -> counts of what they did, in the window
    prs, issues, msgs = {}, {}, []
    direct = collections.defaultdict(collections.Counter)
    direct_list = []
    branch_list = []  # commits on non-default branches, not on main yet
    lin_moves = collections.Counter()  # who changes Linear state: people vs integrations
    feed = []
    for source, ts, kind, actor, atype, ref, payload in rows:
        p = json.loads(payload)
        if source == 'linear' and kind == 'issue_created':
            issues.setdefault(ref, dict(ref=ref, prs=[], agent_events=0, human_events=0, state='', type=''))
            issues[ref].update(title=p['title'], url=p['url'], assignee=p['assignee'], created=ts,
                               project=p.get('project'))
    for source, ts, kind, actor, atype, ref, payload in rows:
        p = json.loads(payload)
        if kind == 'pr_opened':
            prs[ref] = dict(ref=ref, repo=ref.split('#')[0], author=actor, author_type=atype, opened=ts,
                            merged=None, closed=None, checks='NONE', human_review=False, first_review=None, any_review=False,
                            rubber_stamp=False, **{k: p[k] for k in ('title', 'url', 'additions', 'deletions', 'linear')})
        pr = prs.get(ref)
        if pr:
            pr['updated'] = ts
            if kind == 'pr_merged': pr['merged'] = ts
            if kind == 'pr_closed': pr['closed'] = ts
            if kind == 'checks': pr['checks'], pr['sha'] = p['state'], p['sha']
            if kind == 'pr_body': pr['claim'], pr['proof'] = p['claim'], p['proof']
            if kind in ('review', 'pr_comment') and actor != pr['author']:
                pr['any_review'] = True
                if atype == 'human':
                    pr['human_review'] = True
                    pr['first_review'] = pr['first_review'] or ts
                    if kind == 'review' and p.get('state') == 'APPROVED' and p.get('body_len', 0) == 0:
                        pr['rubber_stamp'] = True
        if source == 'linear' and ref in issues and kind != 'issue_created':
            it = issues[ref]
            if kind in ('issue_state_seen', 'issue_state'):
                it.update(state=p.get('state') or p.get('to'), type=p['type'], updated=ts)
            if atype in ('agent', 'bot'): it['agent_events'] += 1
            if kind == 'issue_state':
                if p['type'] == 'started' and not it.get('started_at'): it['started_at'] = ts
                if p['type'] == 'completed': it['completed_at'] = ts
                if ts >= since: lin_moves['people' if atype == 'human' else 'integrations'] += 1
            if atype == 'human': it['human_events'] += 1
        if ts >= since and atype in ('human', 'agent'):
            if kind == 'pr_opened':
                a = acts[who(actor)]; a['prs'] += 1; a['agent_prs'] += atype == 'agent'; a['prs_linear'] += bool(p['linear'])
            elif kind in ('review', 'pr_comment') and pr and actor != pr['author'] and atype == 'human':
                acts[who(actor)]['reviews'] += 1
            elif kind == 'direct_commit':
                acts[who(actor)]['direct'] += 1
            elif kind == 'branch_commit':
                acts[who(actor)]['branch'] += 1
            elif source == 'linear' and atype == 'human':
                acts[who(actor)]['linear'] += 1
        if kind == 'direct_commit' and ts >= since:
            direct[ref.split('@')[0]][atype] += 1
            direct_list.append([ts, ref.split('@')[0], who(actor), atype])
        if kind == 'branch_commit' and ts >= since:
            branch_list.append([ts, ref.split('@')[0], who(actor), atype, ref.split('@', 1)[1]])
        if kind == 'message' and ts >= since:
            msgs.append(dict(ts=ts, channel=ref, actor=who(actor), type=atype, text=p.get('text', ''), linear=p.get('linear', [])))
        if kind not in ('checks', 'issue_state_seen', 'pr_body') and ts >= since:
            label = p.get('title') or p.get('message') or p.get('to') or (p.get('text') or '')[:140] or p.get('state') or ''
            feed.append([ts, source, kind, who(actor), atype, ref, label, None])

    # ---- a project is a repo (every repo active in the window). Linear is attached to repos, never the other way:
    # a repo's Linear project comes from config, else from the PRs that name its issues.
    exclude = set(CFG['exclude_repos'])
    repo_last_commit = {}  # repo -> newest commit on any branch
    for r in rows:
        if r[2] in ('commit', 'direct_commit', 'branch_commit'):
            repo = re.split('[#@]', r[5])[0]
            repo_last_commit[repo] = max(repo_last_commit.get(repo, ''), r[1])
    active = {re.split('[#@]', r[5])[0] for r in rows
              if r[2] in ('commit', 'direct_commit', 'branch_commit') and r[1] >= active_since} - exclude
    votes = collections.defaultdict(collections.Counter)  # repo -> Linear project, from PRs naming issues
    for pr in prs.values():
        for k in pr['linear']:
            if issues.get(k, {}).get('project'):
                votes[pr['repo']][issues[k]['project']] += 1
    repo_linear = {r: repo2p.get(r) or (votes[r].most_common(1)[0][0] if votes[r] else None) for r in sorted(active)}
    linear2repo = {}  # each Linear project's home repo: first listed in config, else most PRs
    for r, lp in repo2p.items():
        linear2repo.setdefault(lp, r)
    by_lp = collections.defaultdict(collections.Counter)
    for r, c in votes.items():
        for lp, n in c.items():
            by_lp[lp][r] += n
    for lp, c in by_lp.items():
        linear2repo.setdefault(lp, c.most_common(1)[0][0])

    for pr in prs.values():
        pr['project'] = pr['repo']
        pr['author_person'] = who(pr['author'])
        for key in pr['linear']:
            if key in issues:
                issues[key]['prs'].append(pr['ref'])
    for i in issues.values():
        i['linear_project'] = i.get('project')
        repos = collections.Counter(prs[r]['repo'] for r in i['prs'])
        i['project'] = repos.most_common(1)[0][0] if repos else linear2repo.get(i['linear_project'])

    first_names = {n.split()[0].lower() for n in acts}
    rx = lambda w: re.compile(r'(?<![\w-])' + re.escape(w.lower()) + r'(?![\w-])')
    words = [(rx(w), linear2repo.get(lp)) for w, lp in keywords if linear2repo.get(lp)] + \
            [(rx(r), r) for r in sorted(active) if r.lower() not in first_names]  # a repo named after a person is no keyword

    def project_of_text(text, linear, channel):
        for k in linear:  # 1. a Linear issue it names
            if issues.get(k, {}).get('project'):
                return issues[k]['project']
        for repo, num in GH_LINK_RE.findall(text):  # 2. a PR or repo link
            if repo in active:
                return repo
        low = text.lower()
        for r, repo in words:  # 3. a repo name or a Linear project keyword
            if r.search(low):
                return repo
        return linear2repo.get(chan2p.get(channel))  # 4. the channel's project

    for m in msgs:
        m['project'] = project_of_text(m.pop('text'), m.pop('linear'), m['channel'])
        if m['type'] == 'human':
            a = acts[who(m['actor'])]; a['slack'] += 1; a['slack_linked'] += bool(m['project'])
    for i in issues.values():
        if i.get('assignee') and (i.get('updated') or i['created']) >= since:
            acts[who(i['assignee'])]['assigned'] += 1
        if i.get('assignee'):
            i['assignee'] = who(i['assignee'])
    people = [dict(name=k, **v) for k, v in acts.items() if k and k != 'ghost']
    commit_list = []  # [ts, repo, person, actor_type, sha, message, where]; where is '#<pr>' or '@<branch>'
    for sid, ts, kind, actor, atype, ref, payload in db.execute(
            "select source_id, ts, kind, actor, actor_type, ref, payload from events "
            "where kind in ('commit', 'direct_commit', 'branch_commit') and ts >= ? order by ts desc", (since,)):
        repo = re.split('[#@]', ref)[0]
        if repo in active:
            commit_list.append([ts, repo, who(actor), atype, sid, json.loads(payload).get('message', ''), ref[len(repo):]])
    for e in feed:
        if e[1] == 'github':
            e[7] = e[5].split('#')[0].split('@')[0]
        elif e[1] == 'linear':
            e[7] = issues.get(e[5], {}).get('project')
        else:
            e[7] = project_of_text(e[6], issue_re(db).findall(e[6].upper()), e[5])

    asks = build_asks(db, prs, issues, commit_list, active, who)
    traces = build_traces(db, prs, asks, who)
    asked = {a[3] for a in asks}
    for pr in prs.values():  # claims only for PRs someone is asked about, to keep data.json small
        if pr['ref'] not in asked:
            pr.pop('claim', None); pr.pop('proof', None)
    out = dict(generated=dt.datetime.now(dt.timezone.utc).isoformat()[:19] + 'Z', since=since, org=ORG,
               sources=sorted({r[0] for r in rows}),
               config={k: CFG[k] for k in ('title', 'tagline', 'theme', 'demo', 'attention', 'standards')} | {'web': WEB},
               prs=[p for p in prs.values() if p['opened'] >= since or (p['merged'] or '') >= since or p['updated'] >= since],
               issues=[i for i in issues.values() if (i.get('updated') or i['created']) >= since],
               commit_list=commit_list,
               msgs=msgs, repo_project={r: r for r in active}, repo_linear=repo_linear, repo_last_commit={r: repo_last_commit[r] for r in active}, people=people, lin_moves=lin_moves, branch_list=branch_list,
               linear_projects=sorted({i['project'] for i in issues.values() if i.get('project')}),
               active_days=ACTIVE_DAYS,
               direct={k: dict(v) for k, v in direct.items()}, direct_list=direct_list, feed=feed[-500:][::-1],
               asks=asks, traces=traces, linear_progress=load_json('linear_progress.json'))
    tmp = os.path.join(HOME, 'data.json.tmp')
    with open(tmp, 'w') as f:
        json.dump(out, f)
    os.replace(tmp, os.path.join(HOME, 'data.json'))
    assigned = sum(1 for m in msgs if m['project'])
    log(f'export: {len(out["prs"])} PRs, {len(out["issues"])} issues, {len(msgs)} slack messages '
        f'({assigned} attached to a project) -> data.json')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--days', type=int, default=CFG['window_days'])
    ap.add_argument('--only', default='github,linear,slack', help="comma list, or 'none' to only re-export")
    a = ap.parse_args()
    ago = lambda n: (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=n)).strftime('%Y-%m-%dT%H:%M:%SZ')
    since, fetch_since, active_since = ago(a.days), ago(max(a.days, ACTIVE_DAYS)), ago(ACTIVE_DAYS)
    sources = {'github': (collect_github, 'GITHUB_TOKEN'), 'linear': (collect_linear, 'LINEAR_API_KEY'), 'slack': (collect_slack, 'SLACK_BOT_TOKEN')}
    only = [] if a.only == 'none' else a.only.split(',')
    if set(only) - set(sources):
        ap.error(f'--only takes none, or any of {",".join(sources)}')
    load_env()
    db = sqlite3.connect(DB)
    db.execute(SCHEMA)
    for name in only:
        fn, token = sources[name]
        fn(db, fetch_since) if os.environ.get(token) else log(f'{name}: skipped (no {token})')
    export(db, since, active_since)


if __name__ == '__main__':
    main()
