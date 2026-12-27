#!/bin/python

import base64, fcntl, json, os, re, shlex, subprocess, sys, tempfile
import concurrent.futures as futures, urllib.request as request
from contextlib import suppress
from functools import partial

history, pending, resolved = [], {}, {}
sys.tracebacklimit = 0

def abort(message = 'Call aborted by user', calls = pending):
  template = { 'type': 'function_call_output', 'output': fail(message) }
  yield from ({ **template, 'call_id': id } for id in calls)

def agent():
  while True:
    with futures.ThreadPoolExecutor() as pool:
      for result in futures.as_completed(pool.submit(execute, *item)
            for item in pending.items()):
        append(result.result())
    for item in generate(history):
      append(item)
    if not pending:
      break

def append(*items):
  for item in items:
    print(json.dumps(ingest(item)), file = log, flush = True)

def compact():
  resolve = abort('Call unresolved at compaction time')
  trigger = { 'type': 'compaction_trigger' }
  for item in generate([*history, *resolve, trigger], verbosity = 0):
    print(json.dumps(item), file = sys.stdout, flush = True)

def die(status, *args):
  print(os.path.basename(sys.argv[0]), *args, file = sys.stderr, sep = ': ')
  sys.exit(status)

def execute(id, call):
  def attach(data, type):
    if data and type and isinstance(type, str):
      data = f'data:{type};base64,{base64.b64encode(data).decode()}'
      if type.startswith('audio/'):
        return { 'type': 'input_audio', 'audio_url': data }
      if type.startswith('image/'):
        return { 'type': 'input_image', 'image_url': data }
      elif type.startswith('video/'):
        return { 'type': 'input_video', 'video_url': data }
      return { 'type': 'input_file', 'file_url': data }
    return None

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
        type = arguments.get('stdout')
      except subprocess.TimeoutExpired as error:
        process = subprocess.CompletedProcess(error.cmd, 124,
          error.stdout or b'', error.stderr or b'')
        type = None

      if attachment := attach(process.stdout, type):
        result['output'] = [{ 'type': 'input_text', 'text': json.dumps({
          'status': process.returncode,
          'stderr': trim(process.stderr, head, tail)
        }) }, attachment]
      else:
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
  try:
    call = request.Request(os.environ['API'], json.dumps({
      'model': os.environ['MODEL'],
      'cache_control': { 'type': 'ephemeral' },
      'input': input,
      'reasoning': { 'enabled': True },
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
              'stdout': { 'type': ['null', 'string'], 'default': None },
              'timeout': { 'type': 'number', 'minimum': 0, 'default': 30 },
              'head': { 'type': 'integer', 'default': 4096 },
              'tail': { 'type': 'integer', 'default': 16384 }
            },
            'required': ['stdin']
          },
          'strict': False
        },
        {
          'type': 'web_search',
          'search_content_types': ['text', 'image'],
          'user_location': { 'type': 'approximate' }
        }
      ]
    }).encode('utf-8'), {
      'Authorization': f'Bearer {os.environ['KEY']}',
      'Content-Type': 'application/json',
      'X-Session-Id': 'ua'
    })
  except KeyError as error:
    die(1, f'{error.args[0]} is not set')

  for chunk in stream(call):
    with suppress(KeyError, TypeError):
      die(1, chunk['error']['message'])
    with suppress(KeyError, TypeError):
      die(1, chunk['response']['error']['message'])
    with suppress(KeyError, TypeError):
      if chunk['type'] == 'error':
        die(1, chunk['message'])
      if chunk['type'] == 'response.output_item.done':
        yield chunk['item']
      render(chunk, verbosity)

def ingest(item):
  match item['type']:
    case 'configuration_update':
      if history and history[-1]['type'] == 'configuration_update':
        history[-1].update(item)
        return item
    case 'function_call':
      id = item['call_id']
      pending[id] = item
      resolved.pop(id, None)
    case 'function_call_output':
      id = item['call_id']
      if pending.pop(id, None):
        resolved[id] = len(history)
      elif id in resolved:
        history[resolved[id]] = item
        return item
  history.append(item)
  return item

def init(write = False):
  try:
    path = os.environ.setdefault('LOG', 'ua.log')
    if not path:
      die(1, 'LOG is not set')
    if write:
      log = open(path, 'a+', encoding = 'utf-8')
      fcntl.flock(log, fcntl.LOCK_EX | fcntl.LOCK_NB)
      log.seek(0)
    else:
      log = open(path, 'r', encoding = 'utf-8')
  except OSError as error:
    die(1, path, error.strerror or error)
  try:
    for item in log:
      if item := item.strip():
        ingest(json.loads(item))
  except Exception:
    die(1, path, 'Invalid NDJSON log file')
  return log

def recap(items = history):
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
        case 'configuration_update':
          yield 'Reasoning effort: ' + item['reasoning']['effort'], 'action'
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

def stream(call, timeout = 30):
  try:
    with request.urlopen(call, timeout = timeout) as stream:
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

def strip(message = 'Attachment stripped by user'):
  for item in reversed(history):
    match item['type']:
      case 'function_call_output':
        with suppress(Exception):
          result = json.loads(item['output'][0]['text'])
          result['stdout'] = result.get('stdout') or f'[{message}]'
          yield { **item, 'output': json.dumps(result) }
      case 'configuration_update':
        continue
      case 'message':
        if item.get('role') == 'assistant':
          break
      case _:
        break

def usage():
  print(f'''\
Usage: {os.path.basename(sys.argv[0])} ACTION [ARG]...
Actions:
  abort [ID]...   abort function calls (default: all pending)
  agent           request a response from the model
  compact         compact the conversation history to stdout
  effort EFFORT   set the model reasoning effort
  pretty          highlight the conversation history
  recap           print the conversation history
  strip           remove unacknowledged attachments
  system          add a system message to the conversation
  user            add a user message to the conversation
Environment:
  API, KEY, LOG, MODEL, SHELL
''', end = '', file = sys.stderr)
  sys.exit(64)

match sys.argv[1:]:
  case ['abort', *_]:
    log = init(write = True)
    for id in sys.argv[2:]:
      if id not in pending and id not in resolved:
        die(1, id, 'Function call not found')
    append(*abort(calls = sys.argv[2:] or pending))
  case ['agent']:
    log = init(write = True)
    agent()
  case ['compact']:
    log = init(write = False)
    compact()
  case ['effort', _]:
    log = init(write = True)
    append({
      'type': 'configuration_update',
      'reasoning': { 'effort': sys.argv[2] }
    })
  case ['pretty']:
    log = init(write = False)
    for text, role in recap():
      for line in text.splitlines():
        match role:
          case 'developer' | 'system':
            print('\033[34m', line, '\033[0m', sep = '')
          case 'user':
            print('\033[32m', line, '\033[0m', sep = '')
          case 'action':
            print('\033[36m', line, '\033[0m', sep = '')
          case _:
            print(line)
      print()
  case ['recap']:
    log = init(write = False)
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
  case ['strip']:
    log = init(write = True)
    append(*strip())
  case ['system'] | ['user']:
    log = init(write = True)
    if message := solicit():
      append(*abort(calls = pending), {
        'type': 'message',
        'role': sys.argv[1],
        'content': message
      })
  case _:
    usage()
