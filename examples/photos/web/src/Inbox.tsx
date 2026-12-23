import { useMutation } from "@apollo/client/react"
import { useState } from "react"
import { ACCEPT, SEEN, UNFOLLOW, type Notification } from "./operations.ts"

const SAYS = {
  follow: "follows you",
  request: "asks to follow you",
  accept: "accepted your request",
  like: "likes",
  comment: "commented on",
}

export function Inbox({ me, notifications }: { me: string; notifications: Notification[] }) {
  const [seen] = useMutation(SEEN)
  return (
    <section aria-label="Inbox">
      <h1>Inbox</h1>
      <button onClick={() => void seen()}>Mark all as seen</button>
      <ul className="notifications">
        {notifications.map((item) => (
          <li key={item.id} className={item.seen ? "" : "unseen"}>
            <span>
              <a href={`#/person/${item.actor.username}`}>{item.actor.username}</a> {SAYS[item.kind]}
              {item.post && <> <a href={`#/post/${item.post.id}`}>{item.post.headline}</a></>}
            </span>
            {item.kind === "request" && <Answer me={me} who={item.actor.id} />}
          </li>
        ))}
      </ul>
    </section>
  )
}

function Answer({ me, who }: { me: string; who: string }) {
  const [accept] = useMutation(ACCEPT)
  const [refuse] = useMutation(UNFOLLOW)
  const [said, setSaid] = useState("")
  if (said) return <em>{said}</em>
  return (
    <>
      <button onClick={async () => setSaid((await accept({ variables: { me, who } })).data?.update_follow_by_pk ? "Accepted" : "Withdrawn")}>Accept</button>
      <button onClick={async () => setSaid((await refuse({ variables: { follower: who, followee: me } })).data ? "Refused" : "")}>Refuse</button>
    </>
  )
}
