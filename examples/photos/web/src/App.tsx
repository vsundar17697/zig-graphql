import { useMutation, useQuery, useSubscription } from "@apollo/client/react"
import { useEffect, useState } from "react"
import { Explore } from "./Explore.tsx"
import { Feed } from "./Feed.tsx"
import { Inbox } from "./Inbox.tsx"
import { Messages } from "./Messages.tsx"
import { JOIN, ME, NOTIFICATIONS } from "./operations.ts"
import { PostPage } from "./Post.tsx"
import { Profile } from "./Profile.tsx"
import { Share } from "./Share.tsx"

const here = () => location.hash.slice(2).split("/").map(decodeURIComponent)

function useRoute() {
  const [route, setRoute] = useState(here)
  useEffect(() => {
    const moved = () => setRoute(here())
    addEventListener("hashchange", moved)
    return () => removeEventListener("hashchange", moved)
  }, [])
  return route
}

export function App({ me, suggested, leave }: { me: string; suggested: { username: string; name: string }; leave: () => void }) {
  const [screen = "", argument = ""] = useRoute()
  const { data, error, refetch } = useQuery(ME, { variables: { me } })
  const [join, joining] = useMutation(JOIN)
  const { data: news } = useSubscription(NOTIFICATIONS, { ignoreResults: false })
  const missing = data !== undefined && data.person_by_pk === null

  // The first visit makes the profile. Two tabs may both try.
  useEffect(() => {
    if (missing) void join({ variables: suggested }).then(() => refetch(), () => {})
  }, [missing])

  const problem = error ?? joining.error
  if (problem) return <p role="alert">{problem.message}</p>
  const person = data?.person_by_pk
  if (!person) return <p>Loading…</p>
  const notifications = news?.notification ?? []
  const unseen = notifications.filter((item) => !item.seen).length

  return (
    <>
      <nav>
        <strong>Photos</strong>
        <a href="#/">Feed</a>
        <a href="#/explore">Explore</a>
        <a href="#/share">Share</a>
        <a href="#/inbox">Inbox{unseen > 0 && <b className="count">{unseen}</b>}</a>
        <a href={`#/person/${person.username}`}>{person.username}</a>
        <button onClick={leave}>Sign out</button>
      </nav>
      <main>
        {screen === "" && <Feed me={me} />}
        {screen === "explore" && <Explore tag={argument} />}
        {screen === "share" && <Share />}
        {screen === "inbox" && <Inbox me={me} notifications={notifications} />}
        {screen === "person" && <Profile key={argument} me={me} username={argument} />}
        {screen === "post" && <PostPage key={argument} me={me} id={Number(argument)} />}
        {screen === "messages" && <Messages key={argument} me={me} username={argument} />}
      </main>
    </>
  )
}
