#!/usr/bin/env python3
"""A demo board: a made-up engineering team of rock musicians. Albums are repos, tracks are pull requests and tickets.

Usage:  ./demo.py [--seed N] [--host 127.0.0.1] [--port 8766] [--no-serve]

Everything is random (a new band history every run; --seed repeats one) and lives in demo/, apart from your data.
It writes the same events the collector would, then runs the real export, so the demo shows exactly what the board does.
"""
import argparse, datetime as dt, json, os, random, sqlite3

HERE = os.path.dirname(os.path.abspath(__file__))
DEMO = os.path.join(HERE, 'demo')

BANDS = {
    'The Beatles': (['John Lennon', 'Paul McCartney', 'George Harrison', 'Ringo Starr'], {
        'abbey-road': ('Abbey Road', ['Come Together', 'Something', "Maxwell's Silver Hammer", 'Oh! Darling', "Octopus's Garden", 'Here Comes the Sun', 'Because', 'Polythene Pam', 'Golden Slumbers', 'Carry That Weight', 'The End']),
        'revolver': ('Revolver', ['Taxman', 'Eleanor Rigby', "I'm Only Sleeping", 'Love You To', 'Yellow Submarine', 'She Said She Said', 'And Your Bird Can Sing', 'For No One', 'Doctor Robert', 'Tomorrow Never Knows'])}),
    'The Who': (['Pete Townshend', 'Roger Daltrey', 'John Entwistle', 'Keith Moon'], {
        'whos-next': ("Who's Next", ["Baba O'Riley", 'Bargain', 'Love Ain\'t for Keeping', 'My Wife', 'The Song Is Over', 'Going Mobile', 'Behind Blue Eyes', "Won't Get Fooled Again"]),
        'quadrophenia': ('Quadrophenia', ['The Real Me', 'Cut My Hair', 'The Punk and the Godfather', "I'm One", '5:15', 'Sea and Sand', 'Bell Boy', 'Doctor Jimmy', 'The Rock', 'Love, Reign o\'er Me'])}),
    'King Crimson': (['Robert Fripp', 'Adrian Belew', 'Bill Bruford', 'Tony Levin'], {
        'crimson-king': ('In the Court of the Crimson King', ['21st Century Schizoid Man', 'I Talk to the Wind', 'Epitaph', 'Moonchild', 'The Court of the Crimson King']),
        'larks-tongues': ("Larks' Tongues in Aspic", ["Larks' Tongues in Aspic, Part One", 'Book of Saturday', 'Exiles', 'Easy Money', 'The Talking Drum'])}),
    'Led Zeppelin': (['Jimmy Page', 'Robert Plant', 'John Paul Jones', 'John Bonham'], {
        'led-zeppelin-iv': ('Led Zeppelin IV', ['Black Dog', 'Rock and Roll', 'The Battle of Evermore', 'Stairway to Heaven', 'Misty Mountain Hop', 'Four Sticks', 'Going to California', 'When the Levee Breaks']),
        'physical-graffiti': ('Physical Graffiti', ['Custard Pie', 'The Rover', 'In My Time of Dying', 'Trampled Under Foot', 'Kashmir', 'In the Light', 'Ten Years Gone', 'The Wanton Song', 'Sick Again'])}),
    'Pink Floyd': (['Roger Waters', 'David Gilmour', 'Richard Wright', 'Nick Mason'], {
        'dark-side': ('The Dark Side of the Moon', ['Speak to Me', 'Breathe', 'On the Run', 'Time', 'The Great Gig in the Sky', 'Money', 'Us and Them', 'Any Colour You Like', 'Brain Damage', 'Eclipse'])}),
    'Fleetwood Mac': (['Stevie Nicks', 'Christine McVie', 'Lindsey Buckingham', 'Mick Fleetwood'], {
        'rumours': ('Rumours', ['Second Hand News', 'Dreams', 'Never Going Back Again', "Don't Stop", 'Go Your Own Way', 'Songbird', 'The Chain', 'You Make Loving Fun', 'Gold Dust Woman'])}),
    'Solo': (['Kate Bush', 'Joni Mitchell'], {
        'hounds-of-love': ('Hounds of Love', ['Running Up That Hill', 'Hounds of Love', 'The Big Sky', 'Mother Stands for Comfort', 'Cloudbusting', 'And Dream of Sheep', 'Waking the Witch', 'Jig of Life']),
        'hejira': ('Hejira', ['Coyote', 'Amelia', 'Furry Sings the Blues', 'A Strange Boy', 'Hejira', 'Song for Sharon', 'Black Crow', 'Blue Motel Room'])}),
}
FIX = ['timing drift in the bridge', 'the click bleeding into the overheads', 'a clipped fade-out', 'feedback when two amps share a bus', 'the tape running out mid-solo',
       'a race between the drums and the bass', 'off-by-one in the bar count', 'the reverb tail leaking into the next track', 'the wrong key after the modulation', 'a null pointer in the mellotron']
DO = ['double-track the vocals', 'cache the string arrangement', 'split the solo into stems', 'move the mix to 24-track', 'add a backwards guitar loop', 'parallelize the horn section',
      'replace the drum take', 'extract the riff into a library', 'stream the intro instead of loading it', 'add retries to the tape echo', 'upgrade the synthesizer driver', 'index the lyric sheets',
      'compress the room mics', 'port the arrangement to mono']
WHY = ['Listeners hear it on headphones and file a ticket every time.', 'It only shows up on the third chorus, so nobody noticed until mastering.', 'The old take worked live but not on tape.',
       'We keep doing this by hand before every session.', 'The producer asked for it twice.', 'It blocks the mix.']
PROOF = ['Ran the full take 20 times; no drift over 2 ms.', 'A/B test against the old mix: 14 of 15 listeners preferred the new one.', 'Unit tests pass. Played it back on the monitors and on a car stereo.',
         'Rendered both versions and diffed the waveforms; only the bridge changed.', 'Soak test: looped it overnight, no tape hiss above -60 dB.']
COMMIT = ['retake the second verse', 'fix tempo', 'tune the low E', 'trim silence', 'address review: less cowbell', 'address review: more cowbell', 'bounce to stereo', 'add a test for the fade',
          'rename tape_final_FINAL2', 'remove debug tambourine', 'handle an empty reel', 'raise the fader limit', 'revert the gong']
CHAT = ['anyone free to look at {pr}?', 'the {track} build is red again', 'who moved the faders on {album}?', 'lunch?', 'I can hear a hum in {track}, is that us or the building', 'shipping {track} tonight unless someone objects',
        'that solo is forty bars too long', 'my agent rewrote the bass part while I slept and it is better than mine', 'can we please stop pushing straight to main', 'tea', 'is {issue} still happening?',
        'demo went great, only one amp caught fire', 'I need a second pair of ears on {pr}', '{album} is sounding huge', 'reminder: label your tapes', 'the click track is gaslighting me']
ASKING = ['<@{u}> can you check {pr} before we master?', '<@{u}> is the {track} tempo intentional?', '<@{u}> do you want to keep {issue} or drop it?', '<@{u}> which take of {track} are we using?', '<@{u}> your agent merged something at 4am, did you look at it?']
CHANNELS = ['general', 'mixing-desk', 'tour-bus', 'gear', 'songwriting', 'random']
ALERTS = ['CI failed on {album}: the drummer is not deterministic', 'Disk 91% full on tape-machine-2', 'Nightly mixdown finished in 41m', 'Deploy of {album} to vinyl succeeded', 'Amp temperature above 11']


def settings():
    people = [p for members, _ in BANDS.values() for p in members]
    login = lambda p: p.lower().replace(' ', '-')
    return people, login, {
        'github': {'org': 'studio-two', 'web': 'https://github.example'}, 'linear': {'team_keys': ['TRK']}, 'demo': True,
        'people': {p: [login(p)] for p in people},
        'projects': {title: {'repos': [repo], 'channels': [repo]} for _, albums in BANDS.values() for repo, (title, _) in albums.items()},
    }


def generate(db, put, rnd, people, login, now):
    iso = lambda t: t.strftime('%Y-%m-%dT%H:%M:%SZ')
    sha = lambda: f'{rnd.getrandbits(160):040x}'
    uid = {p: f'U{i:08d}' for i, p in enumerate(people)}
    def when(days, agent=False):
        """A moment in the last `days`: people mostly keep studio hours, agents don't."""
        t = now - dt.timedelta(days=rnd.uniform(0, days))
        if not agent or rnd.random() < .5:
            t = t.replace(hour=rnd.choice([10, 11, 12, 14, 15, 16, 17, 18, 20]), minute=rnd.randrange(60))
            if t.weekday() > 4 and rnd.random() < .8:
                t -= dt.timedelta(days=t.weekday() - 4)
        return min(t, now - dt.timedelta(minutes=rnd.randrange(5, 300)))
    later = lambda t, hours: t + dt.timedelta(hours=rnd.expovariate(1 / hours))

    # temperament: what makes the charts worth looking at
    agent_share = {p: rnd.choice([.3, .6, .9, .97]) for p in people}
    cowboys = set(rnd.sample(people, 4))        # push straight to main
    off_linear = set(rnd.sample(people, 7))     # don't use tickets
    quiet = set(rnd.sample(people, 6))          # don't talk in Slack

    issue_n, pr_index, issue_index, repos = 100, [], [], []
    for band, (members, albums) in BANDS.items():
        for repo, (title, tracks) in albums.items():
            crew = members + rnd.sample([p for p in people if p not in members], 3)
            ci, reviewed, busy = rnd.choice([0, .5, .9, .98]), rnd.choice([.2, .5, .8, .95]), rnd.choice([.5, 1, 1.6, 2.5])
            tickets = rnd.random() < .8
            repos.append((repo, title, tracks, crew))

            for k in range(int(18 * busy) if tickets else 0):
                issue_n += 1
                ref, t = f'TRK-{issue_n}', when(44)
                track, who = rnd.choice(tracks), rnd.choice([p for p in crew if p not in off_linear] or crew)
                name = f'{track}: ' + (rnd.choice(DO) if rnd.random() < .5 else 'fix ' + rnd.choice(FIX))
                put(db, 'linear', ref + ':created', iso(t), 'issue_created', who, 'human', ref, title=name, url=f'https://linear.example/studio-two/issue/{ref}', project=title, assignee=who)
                state, kind = 'Backlog', 'backlog'
                for nxt, nk, p in [('Todo', 'unstarted', .85), ('In Progress', 'started', .85), ('Done', 'completed', .72)]:
                    t2 = later(t, 40)
                    if rnd.random() > p or t2 > now:
                        break
                    bot = rnd.random() < .4
                    put(db, 'linear', f'{ref}:{nxt}', iso(t2), 'issue_state', 'GitHub' if bot else who, 'bot' if bot else 'human', ref, frm=state, to=nxt, type=nk)
                    state, kind, t = nxt, nk, t2
                put(db, 'linear', ref + ':seen', iso(t), 'issue_state_seen', 'linear', 'system', ref, state=state, type=kind)
                if rnd.random() < .5:
                    put(db, 'linear', ref + ':c', iso(min(later(t, 10), now)), 'issue_comment', rnd.choice(crew), 'human', ref, body_len=80)
                issue_index.append((ref, name, track, repo, kind, who))

            mine = [i for i in issue_index if i[3] == repo]
            for n in range(1, int(22 * busy) + 1):
                ref, author = f'{repo}#{n}', rnd.choice(crew)
                atype = 'agent' if rnd.random() < agent_share[author] else 'human'
                t = when(40, atype == 'agent')
                linked = rnd.choice(mine) if mine and author not in off_linear and rnd.random() < .75 else None
                track = linked[2] if linked else rnd.choice(tracks)
                fix = rnd.random() < .5
                what = rnd.choice(FIX) if fix else rnd.choice(DO)
                name = linked[1] if linked else f'{track}: {"fix " if fix else ""}{what}'
                put(db, 'github', ref + ':opened', iso(t), 'pr_opened', login(author), atype, ref, title=name + (f' ({linked[0]})' if linked else ''),
                    url=f'https://github.example/studio-two/{repo}/pull/{n}', additions=int(rnd.lognormvariate(4.5, 1.3)), deletions=int(rnd.lognormvariate(3, 1.4)),
                    files=rnd.randrange(1, 20), branch=f'{login(author)}/take-{n}', linear=[linked[0]] if linked else [])
                put(db, 'github', ref + ':body', iso(t), 'pr_body', login(author), atype, ref,
                    claim=f'{rnd.choice(WHY)} This change is to {name.split(": ", 1)[1]} on "{track}".', proof=rnd.choice(PROOF) if rnd.random() < .7 else '')
                head = None
                for _ in range(rnd.choice([1, 1, 2, 3, 5])):
                    head = sha()
                    t = min(t + dt.timedelta(minutes=rnd.randrange(5, 90)), now)
                    put(db, 'github', head, iso(t), 'commit', login(author), atype, ref, message=f'{track}: {rnd.choice(COMMIT)}')
                state = 'NONE' if rnd.random() > ci else rnd.choices(['SUCCESS', 'FAILURE'], [.88, .12])[0]
                put(db, 'github', f'{ref}:check', iso(t), 'checks', 'ci', 'system', ref, state=state, sha=head)
                fate = rnd.random()
                end = later(t, 14)
                if rnd.random() < (reviewed if fate < .82 else .3):
                    t = later(t, 8)
                    if t < now:
                        put(db, 'github', f'{ref}:rev', iso(t), 'review', login(rnd.choice([p for p in crew if p != author])), 'human', ref,
                            state=rnd.choice(['APPROVED', 'APPROVED', 'COMMENTED', 'CHANGES_REQUESTED']), body_len=rnd.choice([0, 40, 300]))
                        end = later(t, 3)
                if fate < .82 and end < now:
                    put(db, 'github', ref + ':merged', iso(end), 'pr_merged', login(author), 'human', ref)
                elif fate > .95 and end < now:
                    put(db, 'github', ref + ':closed', iso(end), 'pr_closed', login(author), atype, ref)
                pr_index.append((ref, track, repo, n))

            for who in crew:
                for _ in range(rnd.randrange(10, 45) if who in cowboys and rnd.random() < .6 else rnd.choice([0, 0, 0, 1, 3])):
                    put(db, 'github', sha(), iso(when(40, True)), 'direct_commit', login(who), 'agent' if rnd.random() < agent_share[who] else 'human',
                        f'{repo}@main', message=f'{rnd.choice(tracks)}: {rnd.choice(COMMIT)}')
            for _ in range(rnd.choice([0, 0, 2, 6])):
                who = rnd.choice(crew)
                put(db, 'github', sha(), iso(when(25)), 'branch_commit', login(who), 'human', f'{repo}@{login(who)}/outtakes', message=f'{rnd.choice(tracks)}: {rnd.choice(COMMIT)}')

    chans = CHANNELS + [r[0] for r in repos]
    cid = {c: f'C{i:08d}' for i, c in enumerate(chans + ['alerts'])}
    def say(ch, t, who, atype, text):
        ts = f'{t.timestamp():.6f}'
        put(db, 'slack', f'{cid[ch]}:{ts}', iso(t), 'message', who, atype, '#' + ch, text=text, thread=None, linear=[w.strip('?,.') for w in text.split() if w.startswith('TRK-')])
    def fill(text, repo=None):
        r = next((x for x in repos if x[0] == repo), None) or rnd.choice(repos)
        ref, track, rr, n = rnd.choice([p for p in pr_index if p[2] == r[0]])
        issue = rnd.choice([i for i in issue_index if i[3] == r[0]] or issue_index)
        return text.format(pr=f'https://github.example/studio-two/{rr}/pull/{n}', track=track, album=r[1], issue=issue[0], u=uid[rnd.choice(people)])
    homes = {p: rnd.sample(CHANNELS, 2) + [r[0] for r in repos if p in r[3]] for p in people}
    for p in people:
        for _ in range(rnd.randrange(2, 12) if p in quiet else rnd.randrange(30, 130)):
            ch = rnd.choice(homes[p])
            say(ch, when(30), p, 'human', fill(rnd.choice(ASKING if rnd.random() < .08 else CHAT), ch))
    for _ in range(160):
        say('alerts', when(30, True), 'studio-monitor', 'bot', fill(rnd.choice(ALERTS)))
    for _ in range(60):
        say(rnd.choice(CHANNELS), when(30, True), 'Claude', 'agent', fill('Finished {track}: opened {pr}'))

    progress = {}
    for repo, title, _, _ in repos:
        done = [i[4] == 'completed' for i in issue_index if i[3] == repo]
        if done:
            progress[title] = dict(pct=round(100 * sum(done) / len(done), 1), due=None, url='https://linear.example')
            for side in ('Side A', 'Side B'):
                progress[f'{title} / {side}'] = dict(pct=round(rnd.uniform(10, 95), 1), due=None, url='https://linear.example')
    day = lambda n: (now + dt.timedelta(days=n)).strftime('%Y-%m-%d')
    a, b = rnd.sample([r for r in repos if r[1] in progress], 2)
    milestones = [
        dict(id='m1', goal=f'Master "{a[1]}" and send it to the pressing plant', owner=rnd.choice(a[3]), due=day(rnd.randrange(8, 25)), repos=[a[0]], linear=[a[1]], keywords=[],
             measure=dict(type='linear', source=a[1]), created=day(-30), edited_by=a[3][0], edited_at=iso(now)),
        dict(id='m2', goal='Sell a million copies', owner=rnd.choice(b[3]), due=day(60), repos=[b[0]], linear=[], keywords=['mix', 'mono'],
             measure=dict(type='number', current=rnd.randrange(200, 700), target=1000, unit='thousand sold', by=b[3][0], at=iso(now - dt.timedelta(days=2))),
             created=day(-45), edited_by=b[3][0], edited_at=iso(now)),
    ]
    return dict(slack_meta=dict(url='https://slack.example/', users={v: k for k, v in uid.items()}), linear_progress=progress,
                milestones=dict(rev=1, milestones=milestones), verdicts=dict(verdicts=[]))


def build(seed):
    """Make demo/ from scratch. Must run before config is imported: it points config and data at demo/."""
    people, login, cfg = settings()
    os.makedirs(DEMO, exist_ok=True)
    for f in ('genchi.db', 'data.json', 'milestones.json', 'milestones.history.jsonl', 'verdicts.json'):
        if os.path.exists(os.path.join(DEMO, f)):
            os.remove(os.path.join(DEMO, f))
    def save(name, obj):
        with open(os.path.join(DEMO, name), 'w', encoding='utf-8') as f:
            json.dump(obj, f, indent=1, ensure_ascii=False)

    save('config.json', cfg)
    os.environ.update(GENCHI_HOME=DEMO, GENCHI_CONFIG=os.path.join(DEMO, 'config.json'))
    import collect
    assert collect.HOME == DEMO, 'the demo must never touch real data'
    now = dt.datetime.now(dt.timezone.utc)
    db = sqlite3.connect(collect.DB)
    db.execute(collect.SCHEMA)
    for name, obj in generate(db, collect.put, random.Random(seed), people, login, now).items():
        save(name + '.json', obj)
    db.commit()
    ago = lambda n: (now - dt.timedelta(days=n)).strftime('%Y-%m-%dT%H:%M:%SZ')
    collect.export(db, ago(collect.CFG['window_days']), ago(collect.CFG['active_days']))
    db.close()


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--seed', type=int, default=None)
    ap.add_argument('--host', default=None)
    ap.add_argument('--port', type=int, default=8766)
    ap.add_argument('--no-serve', action='store_true')
    a = ap.parse_args()
    seed = a.seed if a.seed is not None else random.randrange(10 ** 6)
    print(f'seed {seed}')
    build(seed)
    if not a.no_serve:
        import serve
        serve.main(a.port, a.host)
