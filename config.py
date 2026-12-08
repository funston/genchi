"""Settings: config.default.json, overridden by config.json (yours, not in git). See README.md for every key.

GENCHI_CONFIG  your config file   (default: config.json beside this file)
GENCHI_HOME    where data is kept (default: data/ beside this file)
Tokens come from the environment, or from a .env file beside this one (KEY=value lines).
"""
import json, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
HOME = os.path.abspath(os.environ.get('GENCHI_HOME') or os.path.join(HERE, 'data'))
PATH = os.path.abspath(os.environ.get('GENCHI_CONFIG') or os.path.join(HERE, 'config.json'))
FREE = {'people', 'projects'}  # their keys are names you choose, so they are not checked


def merge(base, over, where=''):
    """base with over's values on top: objects merge, everything else replaces. A key base lacks is a typo."""
    out = dict(base)
    for k, v in over.items():
        if k.startswith('_'):  # a note to self
            continue
        if k not in base:
            raise ValueError(f'unknown setting "{where}{k}" (known: {", ".join(base)})')
        want = (int, float) if type(base[k]) in (int, float) else type(base[k])
        if not isinstance(v, want) or (isinstance(v, bool) and want is not bool):
            raise ValueError(f'"{where}{k}" should look like {json.dumps(base[k], ensure_ascii=False)}')
        out[k] = merge(base[k], v, f'{where}{k}.') if isinstance(v, dict) and k not in FREE else v
    return out


def load(path=PATH):
    with open(os.path.join(HERE, 'config.default.json'), encoding='utf-8') as f:
        base = json.load(f)
    if not os.path.exists(path):
        return base
    try:
        with open(path, encoding='utf-8') as f:
            return merge(base, json.load(f))
    except ValueError as e:
        sys.exit(f'{path}: {e}')


def load_env(path=os.path.join(HERE, '.env')):
    """Tokens from .env, unless the environment already has them."""
    if os.path.exists(path):
        with open(path, encoding='utf-8') as f:
            for line in f:
                key, eq, val = line.strip().removeprefix('export ').partition('=')
                if eq and not key.startswith('#'):
                    os.environ.setdefault(key.strip(), val.strip().strip('\'"'))


CFG = load()
os.makedirs(HOME, exist_ok=True)
