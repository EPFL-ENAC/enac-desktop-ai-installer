import { beforeEach, describe, expect, it, vi } from 'vitest'

const { invoke, listen } = vi.hoisted(() => ({ invoke: vi.fn(), listen: vi.fn() }))
vi.mock('@tauri-apps/api/core', () => ({ invoke }))
vi.mock('@tauri-apps/api/event', () => ({ listen }))

import {
  configureJan,
  installJan,
  janStatus,
  launchJan,
  onPortalLogin,
  portalClose,
  portalCreateKey,
  portalGetForm,
  portalListKeys,
  portalStartLogin,
  portalUseKey,
  quitApp,
  smokeTest,
} from './ipc'

beforeEach(() => {
  invoke.mockReset()
  invoke.mockResolvedValue(undefined)
})

describe('ipc wrappers', () => {
  it('maps every command to its Rust name', async () => {
    await janStatus('stable')
    await installJan('stable')
    await configureJan('stable', 'tok', false)
    await launchJan('stable')
    await smokeTest('tok')
    await portalStartLogin()
    await portalGetForm()
    await portalCreateKey('Alice')
    await portalListKeys()
    await portalUseKey(1462)
    await portalClose()
    await quitApp()

    expect(invoke.mock.calls.map(([command]) => command)).toEqual([
      'jan_status',
      'install_jan',
      'configure_jan',
      'launch_jan',
      'smoke_test',
      'portal_start_login',
      'portal_get_form',
      'portal_create_key',
      'portal_list_keys',
      'portal_use_key',
      'portal_close',
      'quit_app',
    ])
  })

  it('sends the channel, the token and the fresh-install flag', async () => {
    await janStatus('nightly')
    expect(invoke).toHaveBeenLastCalledWith('jan_status', { channel: 'nightly' })

    await configureJan('nightly', 'tok', true)
    expect(invoke).toHaveBeenLastCalledWith('configure_jan', {
      channel: 'nightly',
      token: 'tok',
      freshInstall: true,
    })

    await smokeTest('tok')
    expect(invoke).toHaveBeenLastCalledWith('smoke_test', { token: 'tok' })
  })

  it('forwards the portal-login event payload', async () => {
    const unlisten = vi.fn()
    listen.mockResolvedValue(unlisten)
    const handler = vi.fn()

    const result = await onPortalLogin(handler)
    const [, onEvent] = listen.mock.calls[0]
    onEvent({ payload: { ok: true, error: null } })

    expect(listen).toHaveBeenCalledWith('portal-login', expect.any(Function))
    expect(handler).toHaveBeenCalledWith({ ok: true, error: null })
    expect(result).toBe(unlisten)
  })

  it('sends the portal key arguments', async () => {
    await portalCreateKey('Alice', 'ENAC')
    expect(invoke).toHaveBeenLastCalledWith('portal_create_key', { name: 'Alice', unit: 'ENAC' })

    await portalCreateKey('Bob')
    expect(invoke).toHaveBeenLastCalledWith('portal_create_key', { name: 'Bob', unit: null })

    await portalUseKey(834)
    expect(invoke).toHaveBeenLastCalledWith('portal_use_key', { id: 834 })
  })
})
