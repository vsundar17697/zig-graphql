/** Who the console asks as. Held in memory only: never stored with the endpoint. */
export interface Identity {
  adminSecret: string
  /** Empty asks as the administrator. */
  role: string
  /** A bearer token, used instead of the admin secret. */
  token: string
}

export const anonymous: Identity = { adminSecret: "", role: "", token: "" }

export function identityHeaders(identity: Identity): Record<string, string> {
  if (identity.token) return { authorization: `Bearer ${identity.token}` }
  const headers: Record<string, string> = {}
  if (identity.adminSecret) headers["x-hasura-admin-secret"] = identity.adminSecret
  if (identity.role) headers["x-hasura-role"] = identity.role
  return headers
}
