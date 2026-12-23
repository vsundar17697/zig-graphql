export interface Addresses {
  /** The GraphQL URL. */
  endpoint: string
  /** The management listener. */
  management: string
}

/** Where a server is when it was started as documented: the one that serves this page, or beside it. */
export function defaultAddresses(page: { protocol: string; hostname: string; origin?: string; pathname?: string }): Addresses {
  const host = page.hostname || "localhost"
  const scheme = page.protocol === "https:" ? "https:" : "http:"
  return { endpoint: `${scheme}//${host}:8080/v1/graphql`, management: page.pathname?.startsWith("/console/") && page.origin ? page.origin : `${scheme}//${host}:9000` }
}

/** A sentence for the person who typed them, or null. */
export function problemWith({ endpoint, management }: Addresses): string | null {
  for (const [what, url] of [
    ["GraphQL URL", endpoint],
    ["Management URL", management],
  ]) {
    try {
      if (!["http:", "https:"].includes(new URL(url).protocol)) return `The ${what} must start with http:// or https://`
    } catch {
      return `The ${what} is not a URL`
    }
  }
  return null
}
