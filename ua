#!/bin/python

import fcntl, json, os, re, shlex, subprocess, sys, tempfile, urllib.request
import concurrent.futures as futures
from contextlib import suppress
from functools import partial

items, pending = [], {}
sys.tracebacklimit = 0

def abort(message = 'Call aborted by user'):
  for id in pending:
    append({ 'type': 'function_call_output', 'call_id': id,
      'output': fail(message) })
  pending.clear()

def agent():
  while True:
    with futures.ThreadPoolExecutor() as pool:
      for result in futures.as_completed(pool.submit(execute, *item)
          for item in pending.items()):
        append(result.result())
    pending.clear()

    for item in generate(items):
      with suppress(KeyError, TypeError):
        if item['type'] == 'function_call':
          pending[item['call_id']] = item
        append(item)
    if not pending:
      break

def append(item):
  print(json.dumps(item), file = log, flush = True)
  items.append(item)

def die(status, *args):
  print(os.path.basename(sys.argv[0]), *args, file = sys.stderr, sep = ': ')
  sys.exit(status)

def execute(id, call):
  def trim(data, head, tail):
    if len(data) > head + tail:
      head = re.sub(rb'[^\n]*$', b'', data[:head])
      tail = re.sub(rb'^[^\n]*', b'', data[-tail:])
      skip = len(data) - len(head) - len(tail)
      data = head + f'[{skip} bytes suppressed]'.encode('utf-8') + tail
    with suppress(UnicodeError):
      return data.decode('utf-8')
    return '[Binary output suppressed]'

  result = { 'type': 'function_call_output', 'call_id': id }
  if call.get('name') == 'shell' and 'arguments' in call:
    try:
      arguments = json.loads(call['arguments'])
      stdin = arguments['stdin'].encode('utf-8')
      if stdin and not stdin.endswith(b'\n'):
        stdin += b'\n'
      head = int(max(arguments.get('head', 4096), 0))
      tail = int(max(arguments.get('tail', 16384), 1))
      try:
        process = subprocess.run(os.environ.get('SHELL', ''),
          capture_output = True, input = stdin,
          timeout = arguments.get('timeout', 30) or None)
      except subprocess.TimeoutExpired as error:
        process = subprocess.CompletedProcess(error.cmd, 124,
          error.stdout or b'', error.stderr or b'')
      result['output'] = json.dumps({
        'status': process.returncode,
        'stdout': trim(process.stdout, head, tail),
        'stderr': trim(process.stderr, head, tail)
      })
    except PermissionError:
      result['output'] = fail('Permission denied')
    except Exception:
      result['output'] = fail('Invalid arguments')
  else:
    result['output'] = fail('Invalid function call')
  return result

def fail(message):
  return json.dumps({ 'error': { 'message': message } })

def generate(input, verbosity = 1 + sys.stdout.isatty()):
  if reasoning := os.environ.get('REASONING'):
    reasoning = { 'enabled': True, 'effort': reasoning }
  else:
    reasoning = { 'enabled': reasoning is None }

  try:
    request = urllib.request.Request(os.environ['API'], json.dumps({
      'model': os.environ['MODEL'],
      'cache_control': { 'type': 'ephemeral' },
      'input': input,
      'reasoning': reasoning,
      'safety_identifier': os.environ['KEY'][-16:],
      'store': False,
      'stream': True,
      'tools': [
        {
          'type': 'function',
          'name': 'shell',
          'description': 'Run a bash script supplied on stdin',
          'parameters': {
            'type': 'object',
            'properties': {
              'stdin': { 'type': 'string' },
              'head': { 'type': 'integer', 'default': 4096 },
              'tail': { 'type': 'integer', 'default': 16384 },
              'timeout': { 'type': 'number', 'minimum': 0, 'default': 30 }
            },
            'required': ['stdin']
          }
        },
        { 'type': 'web_search' }
      ]
    }).encode('utf-8'), {
      'Authorization': f'Bearer {os.environ['KEY']}',
      'Content-Type': 'application/json',
      'X-Session-Id': 'ua'
    })
  except KeyError as error:
    die(1, f'{error.args[0]} is not set')

  for chunk in stream(request):
    with suppress(KeyError, TypeError):
      die(1, chunk['error']['message'])
    with suppress(KeyError, TypeError):
      if chunk['type'] == 'response.output_item.done':
        yield chunk['item']
      render(chunk, verbosity)

def recap():
  for item in items:
    with suppress(KeyError, TypeError, ValueError):
      match item['type']:
        case 'message':
          if isinstance(item['content'], list):
            for content in item['content']:
              for kind in 'text', 'refusal':
                with suppress(KeyError, TypeError):
                  yield content[kind].strip('\n'), item['role']
              for annotation in content['annotations']:
                with suppress(KeyError, TypeError):
                  yield 'Reference: ' + annotation['url'], item['role']
          if isinstance(item['content'], str):
            yield item['content'].strip('\n'), item['role']
        case 'function_call':
          yield 'Function call: id ' + item['call_id'], 'action'
        case 'web_search_call':
          yield 'Web search call', 'action'

def render(chunk, verbosity):
  echo = partial(print, end = '\n\n', flush = True)
  match chunk['type'] if verbosity >= 1 else None:
    case 'response.output_text.delta' | 'response.refusal.delta':
      echo(chunk['delta'], end = '')
    case 'response.output_text.done' | 'response.refusal.done':
      echo()
    case 'response.content_part.done':
      for annotation in chunk['part']['annotations']:
        with suppress(KeyError, TypeError):
          echo('Reference:', annotation['url'])
    case 'response.incomplete':
      if reason := chunk['response']['incomplete_details']['reason']:
        echo('Truncated:', reason)
  match chunk['type'] if verbosity >= 2 else None:
    case 'response.output_item.added':
      match chunk['item']['type']:
        case 'function_call':
          echo('Working...')
        case 'reasoning':
          echo('Thinking...')
        case 'web_search_call':
          echo('Searching...')

def solicit():
  try:
    if not sys.stdin.isatty():
      sys.stdin.reconfigure(encoding = 'utf-8', errors = 'strict')
      return sys.stdin.read().strip('\n')
    with tempfile.NamedTemporaryFile() as tmp:
      if os.system(f'${{EDITOR:-vi}} {shlex.quote(tmp.name)}') != 0:
        sys.exit(1)
      with open(tmp.name, 'r', encoding = 'utf-8') as tmp:
        return tmp.read().strip('\n')
  except OSError as error:
    die(1, error.strerror or error)
  except UnicodeError:
    die(1, 'Invalid UTF-8 input')

def stream(request, timeout = 30):
  try:
    with urllib.request.urlopen(request, timeout = timeout) as stream:
      for line in stream:
        if line.startswith(b'data:'):
          with suppress(json.JSONDecodeError):
            yield json.loads(line[5:])
  except OSError as error:
    with suppress(Exception):
      if (body := json.load(error.fp))['error']['message']:
        yield body
    error = getattr(error, 'reason', None) or error
    error = getattr(error, 'strerror', None) or str(error)
    yield { 'error': { 'message': error } }

def usage():
  print(f'''\
Usage: {os.path.basename(sys.argv[0])} [ACTION]...
Actions:
  abort     abort all pending function calls
  agent     request a response from the model
  recap     print the conversation history
  system    add a system message to the conversation
  user      add a user message to the conversation
Environment:
  API, KEY, LOG, MODEL, REASONING, SHELL
''', end = '', file = sys.stderr)
  sys.exit(64)

try:
  path = os.environ.setdefault('LOG', 'ua.log')
  if path and set(sys.argv[1:]) & { 'abort', 'agent', 'system', 'user' }:
    log = open(path, 'a+', encoding = 'utf-8')
    fcntl.flock(log, fcntl.LOCK_EX | fcntl.LOCK_NB)
    log.seek(0)
  elif path and set(sys.argv[1:]) & { 'recap' }:
    log = open(path, 'r', encoding = 'utf-8')
  else:
    log = open(os.devnull, 'r+', encoding = 'utf-8')
except OSError as error:
  die(1, path or os.devnull, error.strerror or error)

try:
  for item in log:
    if item := item.strip():
      items.append(json.loads(item))
except Exception:
  die(1, log.name, 'Invalid NDJSON log file')

for item in items:
  with suppress(KeyError, TypeError):
    if item['type'] == 'function_call':
      pending[item['call_id']] = item
    if item['type'] == 'function_call_output':
      del pending[item['call_id']]

for action in sys.argv[1:] or ['usage']:
  match action:
    case 'abort':
      abort()
    case 'agent':
      agent()
    case 'recap':
      for text, role in recap():
        for line in text.splitlines():
          match role:
            case 'developer' | 'system':
              print('|', line)
            case 'user':
              print('>', line)
            case 'action':
              print('=', line)
            case _:
              print('<', line)
        print()
    case 'system' | 'user':
      if message := solicit():
        abort()
        append({ 'type': 'message', 'role': action, 'content': message })
    case _:
      usage()
