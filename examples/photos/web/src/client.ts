import { ApolloClient, ApolloLink, HttpLink, InMemoryCache } from "@apollo/client"
import { SetContextLink } from "@apollo/client/link/context"
import { GraphQLWsLink } from "@apollo/client/link/subscriptions"
import { getMainDefinition } from "@apollo/client/utilities"
import { createClient } from "graphql-ws"

/** Subscriptions go over one WebSocket, everything else over HTTP, both with the token of the moment. */
export function connect(url: string, token: () => Promise<string>): ApolloClient {
  const signed = new SetContextLink(async ({ headers }) => ({ headers: { ...headers, authorization: `Bearer ${await token()}` } }))
  const live = new GraphQLWsLink(
    createClient({
      url: url.replace(/^http/, "ws"),
      connectionParams: async () => ({ headers: { Authorization: `Bearer ${await token()}` } }),
      // Also when it was closed because the token ran out: the next one has a new token.
      shouldRetry: () => true,
    }),
  )
  return new ApolloClient({
    link: ApolloLink.split(
      ({ query }) => {
        const main = getMainDefinition(query)
        return main.kind === "OperationDefinition" && main.operation === "subscription"
      },
      live,
      signed.concat(new HttpLink({ uri: url })),
    ),
    cache: new InMemoryCache({
      typePolicies: {
        follow: { keyFields: ["follower_id", "followee_id"] },
        reaction: { keyFields: ["post_id", "person_id"] },
        photo: { keyFields: ["post_id", "position"] },
      },
    }),
    defaultOptions: { watchQuery: { fetchPolicy: "cache-and-network" } },
  })
}
