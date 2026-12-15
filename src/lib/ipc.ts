import { invoke } from '@tauri-apps/api/core'
import { listen, type UnlistenFn } from '@tauri-apps/api/event'

export interface InstallStatus {
  installed: boolean
  version: string | null
  path: string | null
}

export interface InstallResult {
  version: string
  path: string
}

export type Channel = 'stable' | 'nightly'

export interface SmokeResult {
  ok: boolean
  detail: string | null
  error: string | null
}

export interface PortalForm {
  units: string[]
  existingKey: boolean
}

export interface PortalKeyChoice {
  id: number
  name: string
  pool: string
}

export interface CreatedKey {
  name: string
  token: string
}

export interface AppError {
  kind: string
  message: string
}

export interface BackendLog {
  task: string
  message: string
}

export interface ConfigureJanOutcome {
  settingsPath: string
  created: boolean
  changed: boolean
  backup: string | null
  selectedModelSet: boolean
}

export interface PortalLogin {
  ok: boolean
  error: string | null
}

export const janStatus = (channel: Channel) => invoke<InstallStatus>('jan_status', { channel })
export const installJan = (channel: Channel) => invoke<InstallResult>('install_jan', { channel })
export const configureJan = (channel: Channel, token: string, freshInstall: boolean) =>
  invoke<ConfigureJanOutcome>('configure_jan', { channel, token, freshInstall })
export const launchJan = (channel: Channel) => invoke<void>('launch_jan', { channel })
export const smokeTest = (token: string) => invoke<SmokeResult>('smoke_test', { token })
export const portalReachable = () => invoke<void>('portal_reachable')
export const portalStartLogin = () => invoke<void>('portal_start_login')
export const portalGetForm = () => invoke<PortalForm>('portal_get_form')
export const portalCreateKey = (name: string, unit?: string | null) =>
  invoke<CreatedKey>('portal_create_key', { name, unit: unit ?? null })
export const portalListKeys = () => invoke<PortalKeyChoice[]>('portal_list_keys')
export const portalUseKey = (id: number) => invoke<CreatedKey>('portal_use_key', { id })
export const portalClose = () => invoke<void>('portal_close')
export const quitApp = () => invoke<void>('quit_app')
export const onPortalLogin = (handler: (result: PortalLogin) => void): Promise<UnlistenFn> =>
  listen<PortalLogin>('portal-login', (event) => handler(event.payload))
export const onBackendLog = (handler: (log: BackendLog) => void): Promise<UnlistenFn> =>
  listen<BackendLog>('backend-log', (event) => handler(event.payload))
