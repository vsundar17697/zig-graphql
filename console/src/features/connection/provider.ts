import { DEFAULT_SCOPE, type Provider } from "./oidc"

const STORAGE_KEY = "pg-gql-console.provider"

// A deployment may name its provider when it builds the console.
const built = {
  issuer: (import.meta.env.VITE_OIDC_ISSUER as string | undefined) ?? "",
  clientId: (import.meta.env.VITE_OIDC_CLIENT_ID as string | undefined) ?? "",
  scope: (import.meta.env.VITE_OIDC_SCOPE as string | undefined) ?? DEFAULT_SCOPE,
}

export const isBuiltIn = Boolean(built.issuer && built.clientId)

export function rememberedProvider(): Required<Provider> {
  try {
    return { ...built, ...(JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as Partial<Provider>) }
  } catch {
    return built
  }
}

export const rememberProvider = (provider: Provider) => localStorage.setItem(STORAGE_KEY, JSON.stringify(provider))
