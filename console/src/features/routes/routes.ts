export interface Route {
  name: string
  path: string
  query: string
}

export interface Operation {
  id: string
  method: string
  path: string
  /** The date after which it may be removed, if one is announced. */
  sunset: string
}

export function operationsOf(document: string): Operation[] {
  const { paths } = JSON.parse(document) as {
    paths: Record<string, Record<string, { operationId: string; "x-sunset"?: string }>>
  }
  return Object.entries(paths).flatMap(([path, item]) =>
    Object.entries(item).map(([method, found]) => ({
      id: found.operationId,
      method: method.toUpperCase(),
      path,
      sunset: found["x-sunset"] ?? "",
    })),
  )
}

/** The request that adds `route`, or replaces the one of the same name, and leaves the rest alone. */
export const routeBody = (expected: string, route: Route): string =>
  JSON.stringify({ expected, changes: [{ set: ["endpoints", route.name], value: { method: "GET", ...route } }] })

export async function digest(document: string): Promise<string> {
  // Only secure contexts, `localhost` among them, can hash.
  if (!globalThis.crypto?.subtle) return "unavailable on an insecure origin"
  const hash = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(document))
  return Array.from(new Uint8Array(hash), (b) => b.toString(16).padStart(2, "0")).join("")
}
