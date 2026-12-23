/** Who the console asks as. Held in memory only: never stored with the endpoint. */
export interface Identity {
  adminSecret: string
  /** Empty asks as the administrator. */
  role: string
  /** A bearer token, used instead of the admin secret. */
  token: string
  /** Who signed in, to show. */
  name?: string
  /** When the token ends, if known. */
  expiresAt?: number
}

export const anonymous: Identity = { adminSecret: "", role: "", token: "" }

export function identityHeaders(identity: Identity): Record<string, string> {
  const headers: Record<string, string> = {}
  if (identity.token) headers.authorization = `Bearer ${identity.token}`
  else if (identity.adminSecret) headers["x-hasura-admin-secret"] = identity.adminSecret
  if (identity.role) headers["x-hasura-role"] = identity.role
  return headers
}
