import { ApolloProvider } from "@apollo/client/react"
import { UserManager, WebStorageStateStore } from "oidc-client-ts"
import { createRoot } from "react-dom/client"
import { App } from "./App.tsx"
import { connect } from "./client.ts"
import "./styles.css"

const config = (await (await fetch("/config.json")).json()) as { graphql: string; issuer: string; client: string }
const home = `${location.origin}/`
const people = new UserManager({
  authority: config.issuer,
  client_id: config.client,
  redirect_uri: home,
  post_logout_redirect_uri: home,
  scope: "openid email profile",
  userStore: new WebStorageStateStore({ store: sessionStorage }),
})
if (new URLSearchParams(location.search).has("state")) {
  await people.signinCallback()
  history.replaceState(null, "", home)
}
const user = await people.getUser()
const root = createRoot(document.getElementById("root")!)
if (!user || user.expired) {
  root.render(
    <main className="welcome">
      <h1>Photos</h1>
      <button onClick={() => void people.signinRedirect()}>Sign in</button>
    </main>,
  )
} else {
  const client = connect(config.graphql, async () => {
    const now = await people.getUser()
    if (now && !now.expired) return now.access_token
    await people.signinRedirect()
    throw new Error("signing in again")
  })
  root.render(
    <ApolloProvider client={client}>
      <App
        me={user.profile.sub}
        suggested={{ username: String(user.profile.preferred_username ?? user.profile.sub), name: user.profile.name ?? user.profile.sub }}
        leave={async () => {
          await people.removeUser()
          location.assign(home)
        }}
      />
    </ApolloProvider>,
  )
}
