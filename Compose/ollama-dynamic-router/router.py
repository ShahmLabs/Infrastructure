"""Two-model Ollama proxy: largest model GPU priority, smaller GPU when safe, CPU otherwise.

No periodic inference requests. No unsolicited unloads. The router must be the single
inference entry point for policy enforcement; direct GPU API clients bypass it.
"""
import asyncio
import json
import logging
import os
import time
from aiohttp import ClientSession, ClientTimeout, web

GPU = os.environ.get('GPU_OLLAMA', 'http://ollama:11434').rstrip('/')
CPU = os.environ.get('CPU_OLLAMA', 'http://ollama-cpu:11434').rstrip('/')
PORT = int(os.environ.get('PORT', '11434'))
GPU_VRAM_GIB = float(os.environ.get('GPU_VRAM_GIB', '24'))
GPU_RESERVE_GIB = float(os.environ.get('GPU_RESERVE_GIB', '2.5'))
SMALL_CONTEXT_GIB = float(os.environ.get('SMALL_CONTEXT_GIB', '1.5'))
PRIORITY_MODEL = os.environ.get('GPU_PRIORITY_MODEL', '').strip()
MODEL_KEEP_ALIVE = os.environ.get('ROUTER_KEEP_ALIVE', '30m')
STARTUP_WARM = os.environ.get('ROUTER_WARM_PRIORITY', 'true').lower() == 'true'

LOG = logging.getLogger('ollama-router')
GPU_LOCK = asyncio.Lock()
SESSION = None
START_TASK = None
PRIORITY_COOLDOWN_UNTIL = 0.0
STREAM_EXCLUDE = {'content-length', 'transfer-encoding', 'connection', 'keep-alive', 'content-encoding'}


def model_name(m):
    return m.get('name') or m.get('model') or ''


async def get_json(base, path, payload=None, timeout=15):
    async with SESSION.request('POST' if payload is not None else 'GET', base + path,
                               json=payload, timeout=ClientTimeout(total=timeout)) as result:
        if result.status >= 400:
            raise web.HTTPBadGateway(text=f'{base}{path} returned HTTP {result.status}')
        return await result.json()


async def inventory():
    entries = (await get_json(GPU, '/api/tags')).get('models', [])
    return {model_name(m): m for m in entries if model_name(m)}


def canonical(name, models):
    if name in models:
        return name
    if name + ':latest' in models:
        return name + ':latest'
    return name


def priority(models):
    if PRIORITY_MODEL:
        name = canonical(PRIORITY_MODEL, models)
        if name not in models:
            raise web.HTTPServiceUnavailable(text=f'GPU_PRIORITY_MODEL {PRIORITY_MODEL!r} not installed on GPU backend')
        return name
    return max(models, key=lambda name: int(models[name].get('size') or 0)) if models else None


async def residents():
    return (await get_json(GPU, '/api/ps')).get('models', [])


def gpu_bytes(rows):
    return sum(max(0, int(m.get('size_vram') or 0)) for m in rows)


async def ensure_priority_loaded(models):
    """Called with GPU_LOCK held. Never unloads or generates user tokens."""
    global PRIORITY_COOLDOWN_UNTIL
    chosen = priority(models)
    if not chosen:
        return None, []
    rows = await residents()
    current = next((m for m in rows if model_name(m) == chosen), None)
    if current:
        if int(current.get('size_vram') or 0) < 0.85 * int(current.get('size') or 0):
            raise web.HTTPServiceUnavailable(text=f'Priority model {chosen} is not fully GPU-resident; check GPU capacity and Ollama runner logs')
        return chosen, rows
    if time.monotonic() < PRIORITY_COOLDOWN_UNTIL:
        return chosen, rows
    # Only the priority model may displace a lower-priority idle GPU model.
    # GPU_LOCK means no router-managed GPU request is active. Direct clients
    # bypass this guarantee, so they must use the router for inference.
    estimated_priority = (int(models[chosen].get('size') or 0) / (1024 ** 3)) * 1.20 + SMALL_CONTEXT_GIB
    if gpu_bytes(rows) / (1024 ** 3) + estimated_priority + GPU_RESERVE_GIB > GPU_VRAM_GIB:
        for item in rows:
            other = model_name(item)
            if other != chosen and other in models:
                LOG.warning('Priority reclaim: unload idle secondary %s once before loading %s', other, chosen)
                await get_json(GPU, '/api/generate', {
                    'model': other, 'prompt': '', 'stream': False, 'keep_alive': 0
                }, timeout=30)
        rows = await residents()
    LOG.info('Preloading priority model on GPU: %s', chosen)
    try:
        result = await get_json(GPU, '/api/generate', {
            'model': chosen, 'prompt': '', 'stream': False, 'keep_alive': -1
        }, timeout=240)
        if result.get('error'):
            raise RuntimeError(str(result['error']))
        rows = await residents()
        current = next((m for m in rows if model_name(m) == chosen), None)
        if current is None:
            raise RuntimeError('model did not remain resident after preload')
        if int(current.get('size_vram') or 0) < 0.85 * int(current.get('size') or 0):
            raise RuntimeError('priority model fell back to CPU instead of GPU')
        return chosen, rows
    except Exception as exc:
        PRIORITY_COOLDOWN_UNTIL = time.monotonic() + 180
        LOG.error('Priority preload failed (180s backoff): %s', exc)
        raise web.HTTPServiceUnavailable(text=f'Priority GPU model could not load: {exc}')


def small_fits_gpu(name, models, rows):
    if any(model_name(m) == name for m in rows):
        return True
    used_gib = gpu_bytes(rows) / (1024 ** 3)
    # Conservative bound. Disk-size is not a precise VRAM requirement.
    estimated_gib = (int(models[name].get('size') or 0) / (1024 ** 3)) * 1.25 + SMALL_CONTEXT_GIB
    return used_gib + estimated_gib + GPU_RESERVE_GIB <= GPU_VRAM_GIB


async def ensure_cpu_model(name):
    rows = (await get_json(CPU, '/api/tags')).get('models', [])
    if name not in {model_name(m) for m in rows}:
        raise web.HTTPServiceUnavailable(
            text=f'{name} does not fit conservative GPU budget and is not installed on CPU backend. '
                 f'Install with: docker exec ollama-cpu ollama pull {name}')


async def proxy(request, upstream, data=None):
    url = upstream + request.rel_url.path_qs
    headers = {k: v for k, v in request.headers.items()
               if k.lower() not in ('host', 'content-length', 'connection', 'transfer-encoding')}
    async with SESSION.request(request.method, url, data=data if data is not None else await request.read(),
                               headers=headers, timeout=ClientTimeout(total=None, sock_connect=30)) as remote:
        response = web.StreamResponse(status=remote.status,
                                      headers={k: v for k, v in remote.headers.items()
                                               if k.lower() not in STREAM_EXCLUDE})
        await response.prepare(request)
        async for chunk in remote.content.iter_chunked(65536):
            await response.write(chunk)
        await response.write_eof()
        return response


async def inference(request):
    raw = await request.read()
    try:
        body = json.loads(raw)
        requested = body['model']
    except (ValueError, KeyError, TypeError):
        raise web.HTTPBadRequest(text='JSON body with model is required')
    models = await inventory()
    name = canonical(requested, models)
    if name not in models:
        return await proxy(request, GPU, raw)
    preferred = priority(models)
    # Do not allow small-model calls to evict the priority model.
    # CPU path can run concurrently with active GPU calls.
    if name != preferred and GPU_LOCK.locked():
        await ensure_cpu_model(name)
        body['model'] = name
        body['keep_alive'] = MODEL_KEEP_ALIVE
        LOG.info('CPU (GPU busy): %s', name)
        return await proxy(request, CPU, json.dumps(body).encode('utf-8'))
    use_cpu = False
    async with GPU_LOCK:
        chosen, rows = await ensure_priority_loaded(models)
        if name == chosen:
            body['keep_alive'] = -1
            LOG.info('GPU priority: %s', name)
            return await proxy(request, GPU, json.dumps(body).encode('utf-8'))
        if small_fits_gpu(name, models, rows):
            body['keep_alive'] = MODEL_KEEP_ALIVE
            LOG.info('GPU secondary: %s', name)
            return await proxy(request, GPU, json.dumps(body).encode('utf-8'))
        use_cpu = True
    if use_cpu:
        await ensure_cpu_model(name)
        body['model'] = name
        body['keep_alive'] = MODEL_KEEP_ALIVE
        LOG.info('CPU secondary: %s', name)
        return await proxy(request, CPU, json.dumps(body).encode('utf-8'))



async def warm_once():
    await asyncio.sleep(3)
    try:
        async with GPU_LOCK:
            await ensure_priority_loaded(await inventory())
    except Exception as exc:
        LOG.error('Startup preload failed, no repeated background retries: %s', exc)


async def handler(request):
    if request.path == '/health':
        return web.json_response({'ok': True, 'policy': 'largest GPU priority, second GPU if fits else CPU',
                                  'gpu': GPU, 'cpu': CPU, 'max_models': 2})
    if request.path == '/api/ps' and request.method == 'GET':
        gpu = (await get_json(GPU, '/api/ps')).get('models', [])
        try:
            cpu = (await get_json(CPU, '/api/ps')).get('models', [])
        except Exception:
            cpu = []
        return web.json_response({'models': gpu + cpu})
    if request.method == 'POST' and request.path in ('/api/chat', '/api/generate', '/api/embed', '/api/embeddings'):
        return await inference(request)
    return await proxy(request, GPU)


async def startup(app):
    global SESSION, START_TASK
    SESSION = ClientSession(auto_decompress=False)
    if STARTUP_WARM:
        START_TASK = asyncio.create_task(warm_once())


async def cleanup(app):
    if START_TASK:
        START_TASK.cancel()
        try:
            await START_TASK
        except asyncio.CancelledError:
            pass
    await SESSION.close()


logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
app = web.Application(client_max_size=1024 ** 3)
app.router.add_route('*', '/{tail:.*}', handler)
app.on_startup.append(startup)
app.on_cleanup.append(cleanup)
if __name__ == '__main__':
    web.run_app(app, host='0.0.0.0', port=PORT)
