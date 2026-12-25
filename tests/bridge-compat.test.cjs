// 在鸿蒙工程执行 node --test tests/bridge-compat.test.cjs。使用本机 TypeScript 或 DevEco 附带的编译器。
const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const ts = require(process.env.TYPESCRIPT_PATH || (() => {
  try { return require.resolve('typescript') } catch {
    const sdk = process.env.DEVECO_SDK_HOME || '/Applications/DevEco-Studio.app/Contents/sdk'
    return path.join(sdk, 'default/openharmony/ets/build-tools/ets-loader/node_modules/typescript')
  }
})())

// 运行实际 ArkTS 源码，只在系统边界模拟 GATT 设备和定时器。
function setup(connectImmediately = true) {
  const clients = [], events = [], timers = new Map()
  let nextTimer = 0
  const ble = {
    createGattClientDevice(deviceId) {
      const listeners = {}
      const client = {
        attempts: 0,
        requests: [],
        on(event, fn) { listeners[event] = fn },
        connect() {
          this.attempts++
          if (connectImmediately) this.connected()
        },
        connected() { listeners.BLEConnectionStateChange({ deviceId, state: 2 }) },
        disconnect() {}, close() {},
        disconnected() { listeners.BLEConnectionStateChange({ deviceId, state: 0 }) },
        setBLEMtuSize(size) { this.requests.push(size) },
        negotiated(size) { listeners.BLEMtuChange(size) }
      }
      clients.push(client)
      return client
    }
  }
  function load(file) {
    const source = fs.readFileSync(path.join(__dirname, '../qx_hybrid/src/main/ets', file + '.ets'), 'utf8')
    const js = ts.transpileModule(source, { compilerOptions: {
      target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
    }}).outputText
    const exports = {}
    function dependency(name) {
      if (name === '@kit.ConnectivityKit') return { ble, connection: { getRemoteDeviceName: () => 'test' } }
      if (name === '../bridge/BridgePlugin') return load('bridge/BridgePlugin')
      if (name === './QXBridgeError') return load('bridge/QXBridgeError')
      if (name === './QXBleDefine') return load('plugins/QXBleDefine')
      return {}
    }
    new Function('exports', 'require', 'setTimeout', 'clearTimeout', js)(
      exports, dependency, fn => { timers.set(++nextTimer, fn); return nextTimer }, id => timers.delete(id)
    )
    return exports
  }
  const { QXBlePlugin } = load('plugins/QXBlePlugin')
  const plugin = new QXBlePlugin({}, {})
  function call(action, mtu = 255) {
    const replies = []
    const accepted = plugin.execute({callJS: (_, data) => events.push(data)}, action, { deviceId: 'pile', mtu }, {
      onSuccess: data => replies.push(data), onError: e => replies.push(JSON.parse(e))
    })
    assert.equal(accepted, true)
    return replies
  }
  return { call, clients, events, load, destroy: () => plugin.onDestroy(),
    expire: () => [...timers.values()].forEach(fn => fn()), timers }
}

test('重连同一设备时，旧协商和断开事件不影响新连接', () => {
  const {call, clients, expire, events} = setup()
  call('createBLEConnection')
  const old = call('requestBLEMtu')
  call('closeBluetoothAdapter')
  assert.deepEqual(old.map(r => r.code), [10006])
  call('createBLEConnection')
  const result = call('requestBLEMtu', 160)
  assert.deepEqual(clients[1].requests, [160])
  const count = events.length
  clients[0].negotiated(200)
  clients[0].disconnected()
  assert.equal(events.length, count)
  assert.equal(result.length, 0)
  clients[1].negotiated(144)
  expire()
  assert.deepEqual(result.map(r => r.data.actualMtu), [144])
  assert.equal(old.length, 1)
})

test('销毁后不再回传旧页面请求或事件', () => {
  const {call, destroy, expire, clients, timers, events} = setup()
  call('createBLEConnection')
  const old = call('requestBLEMtu')
  const count = events.length
  destroy()
  assert.equal(timers.size, 0)
  clients[0].negotiated(128)
  clients[0].disconnected()
  expire()
  assert.equal(events.length, count)
  assert.deepEqual(old, [])
})

test('正常协商合并并发请求，保留原超时回包', () => {
  const {call, clients, expire} = setup()
  call('createBLEConnection')
  const a = call('requestBLEMtu'), b = call('requestBLEMtu', 180)
  assert.deepEqual(clients[0].requests, [255])
  clients[0].negotiated(160)
  assert.deepEqual(a[0].data, {deviceId:'pile', requestedMtu:255, actualMtu:160})
  assert.deepEqual(b[0].data, {deviceId:'pile', requestedMtu:180, actualMtu:160})
  const c = call('requestBLEMtu', 140)
  expire()
  assert.equal(c[0].code, 0)
  assert.equal(c[0].data.actualMtu, 140)
})

test('连接尚未完成时关闭再重开，旧超时不能结束新连接', () => {
  const {call, clients, timers} = setup(false)
  const old = call('createBLEConnection')
  call('closeBluetoothAdapter')
  assert.equal(timers.size, 0)
  assert.deepEqual(old.map(r => r.code), [-4])
  const next = call('createBLEConnection')
  clients[0].connected()
  assert.equal(next.length, 0)
  clients[1].connected()
  assert.deepEqual(next.map(r => r.code), [0])
})

test('重复发起连接后关闭适配器，两次旧请求都结束且不干扰重连', () => {
  const {call, clients, timers} = setup(false)
  const first = call('createBLEConnection')
  const second = call('createBLEConnection')
  call('closeBluetoothAdapter')
  assert.equal(timers.size, 0)
  assert.deepEqual(first.map(r => r.code), [-4])
  assert.deepEqual(second.map(r => r.code), [-4])
  const next = call('createBLEConnection')
  clients[1].connected()
  assert.deepEqual(next.map(r => r.code), [0])
})

test('同一设备并发连接时，每次调用都只收到一次连接结果', () => {
  const {call, clients, expire} = setup(false)
  const first = call('createBLEConnection')
  const second = call('createBLEConnection')
  assert.equal(clients[0].attempts, 1)
  clients[0].connected()
  expire()
  assert.deepEqual(first.map(r => r.code), [0])
  assert.deepEqual(second.map(r => r.code), [0])
})

test('并发连接超时沿用旧错误码，随后可以重新连接', () => {
  const {call, clients, expire} = setup(false)
  const first = call('createBLEConnection')
  const second = call('createBLEConnection')
  expire()
  const next = call('createBLEConnection')
  clients[0].connected()
  assert.deepEqual(first.map(r => r.code), [-4])
  assert.deepEqual(second.map(r => r.code), [-4])
  assert.equal(clients[0].attempts, 2)
  assert.deepEqual(next.map(r => r.code), [0])
})

test('主动断开后仍能收到系统延迟送达的断开通知', () => {
  const {call, clients, events} = setup()
  call('createBLEConnection')
  call('closeBLEConnection')
  clients[0].disconnected()
  assert.deepEqual(events.map(e => e.isConnected), [true, false])
})

test('打开失败、主动回传、用户取消各自只回一次，页面之间不串回调', () => {
  const {PageResultCenter: pages} = setup().load('bridge/PageResultCenter')
  const replies = []
  for (const id of ['bad', 'done', 'back']) {
    pages.suspend(id, {
      onSuccess: value => replies.push([id, value]),
      onError: error => replies.push([id, JSON.parse(error).code])
    })
  }
  pages.rejectOpen('bad')
  pages.cancel('bad')
  pages.resolve('done', {orderId: '123'})
  pages.rejectOpen('done')
  pages.cancel('back')
  pages.resolve('back', {})
  assert.deepEqual(replies, [
    ['bad', 1], ['done', {orderId: '123'}], ['back', {cancelled: true}]
  ])
})

// 按 OpenHarmony 的行为模拟亮度：每次修改都重新记录要恢复的值，修改和恢复会渐变地改写系统亮度。
function screen(system) {
  const state = { system, override: -1, before: system, target: system }
  const win = {
    getWindowProperties: () => ({ brightness: state.override }),
    getUIContext: () => ({ getHostContext: () => ({}) }),
    async setWindowBrightness(value) {
      if (value >= 0) state.before = state.system
      state.target = value >= 0 ? Math.round(value * 255) : state.before
      state.override = value
    }
  }
  const wait = fn => {
    const step = state.target - state.system
    state.system += Math.abs(step) < 40 ? step : Math.sign(step) * 40
    setImmediate(fn)
  }
  const settle = () => { state.system = state.target }
  const kits = {
    '@kit.ArkUI': { window: { findWindow: () => win } },
    '@kit.BasicServicesKit': { settings: {
      display: { SCREEN_BRIGHTNESS_STATUS: 'brightness' }, getValueSync: () => String(state.system)
    }}
  }
  const cache = {}
  function load(file) {
    if (cache[file]) return cache[file]
    const source = fs.readFileSync(path.join(__dirname, '../qx_hybrid/src/main/ets', file + '.ets'), 'utf8')
    const js = ts.transpileModule(source, { compilerOptions: {
      target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS
    }}).outputText
    const exports = cache[file] = {}
    new Function('exports', 'require', 'setTimeout', js)(exports, name => kits[name] ??
      (name.startsWith('@') ? {} : load(path.posix.join(path.posix.dirname(file), name))), wait)
    return exports
  }
  const { QXSystemPlugin } = load('plugins/QXSystemPlugin')
  const page = () => {
    const plugin = new QXSystemPlugin({}, { getWindowName: () => 'main' })
    const set = value => new Promise((resolve, reject) => plugin.execute({}, 'setScreenBrightness', { value }, {
      onSuccess: resolve, onError: reject
    }))
    return { plugin, set }
  }
  return { state, settle, page }
}
const flush = () => new Promise(resolve => setTimeout(resolve, 20))

test('连续调整亮度后恢复，系统亮度回到最初的值', async () => {
  const {state, settle, page} = screen(15)
  const {set} = page()
  for (const value of [0.8, 0.3, 0.6]) { await set(value); settle() }
  assert.equal(state.system, 153)
  await set(-1); settle()
  assert.deepEqual([state.system, state.override], [15, -1])
})

test('快速连续调整只执行最后一次，页面销毁后恢复系统亮度', async () => {
  const {state, settle, page} = screen(15)
  const {plugin, set} = page()
  await Promise.all([0.8, 0.2, 0.3, 0.4, 0.5].map(set)); settle()
  assert.equal(state.override, 0.5)
  plugin.onDestroy(); await flush(); settle()
  assert.deepEqual([state.system, state.override], [15, -1])
})

test('多个页面共用窗口时，关闭上层页面恢复下层亮度，最后恢复系统亮度', async () => {
  const {state, settle, page} = screen(15)
  const lower = page(), upper = page()
  await lower.set(0.8); settle()
  await upper.set(0.2); settle()
  upper.plugin.onDestroy(); await flush(); settle()
  assert.equal(state.override, 0.8)
  lower.plugin.setVisible(false); await flush(); settle()
  assert.deepEqual([state.system, state.override], [15, -1])
  lower.plugin.setVisible(true); await flush(); settle()
  await lower.set(-1); settle()
  assert.deepEqual([state.system, state.override], [15, -1])
})
