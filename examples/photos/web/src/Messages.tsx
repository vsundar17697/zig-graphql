import { useMutation, useQuery, useSubscription } from "@apollo/client/react"
import { useState } from "react"
import { MESSAGES, PROFILE, SEND, type Message } from "./operations.ts"
import { Say } from "./Say.tsx"

export function Messages({ me, username }: { me: string; username: string }) {
  const { data, error } = useQuery(PROFILE, { variables: { me, username } })
  if (error) return <p role="alert">{error.message}</p>
  if (!data) return <p>Loading…</p>
  const person = data.person[0]
  return person ? <Talk me={me} other={person.id} name={person.name} /> : <p>Nobody has that name.</p>
}

/** The stream gives the messages so far and then each new one. After a lost connection it starts again, so they are kept by key. */
function Talk({ me, other, name }: { me: string; other: string; name: string }) {
  const [messages, setMessages] = useState<Map<number, Message>>(new Map())
  const [send] = useMutation(SEND)
  const { error } = useSubscription(MESSAGES, {
    variables: { with: other },
    ignoreResults: true,
    onData: ({ data }) =>
      setMessages((known) => new Map([...known, ...(data.data?.message_stream ?? []).map((message) => [message.id, message] as const)])),
  })
  return (
    <section aria-label="Messages">
      <h1>{name}</h1>
      {error && <p role="alert">{error.message}</p>}
      <ol className="messages">
        {[...messages.values()].sort((a, b) => a.id - b.id).map((message) => (
          <li key={message.id} className={message.sender_id === me ? "mine" : ""}>{message.body}</li>
        ))}
      </ol>
      <Say label="Message" most={1000} send={(body) => send({ variables: { to: other, body } })} />
    </section>
  )
}
