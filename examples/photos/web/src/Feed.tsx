import { useQuery, useSubscription } from "@apollo/client/react"
import { useEffect, useRef, useState } from "react"
import { FEED, NEWEST } from "./operations.ts"
import { PostCard } from "./Post.tsx"

const PAGE = 3
const FROM_THE_TOP = 2147483647

/** Each page starts below the last post of the one before, so posts that arrive meanwhile move nothing. */
export function Feed({ me }: { me: string }) {
  const [round, setRound] = useState(0)
  const { data } = useSubscription(NEWEST, { variables: { me } })
  const newest = data?.post[0]?.id
  const known = useRef(newest)
  if (known.current === undefined) known.current = newest
  const more = newest !== undefined && known.current !== undefined && newest > known.current
  return (
    <section aria-label="Feed">
      {more && (
        <button
          className="news"
          onClick={() => {
            known.current = newest
            setRound(round + 1)
          }}
        >
          New posts
        </button>
      )}
      <Pages key={round} me={me} />
    </section>
  )
}

function Pages({ me }: { me: string }) {
  const [starts, setStarts] = useState([FROM_THE_TOP])
  return starts.map((before, index) => (
    <Page key={before} me={me} before={before} next={index === starts.length - 1 ? (last) => setStarts([...starts, last]) : undefined} />
  ))
}

function Page({ me, before, next }: { me: string; before: number; next: ((last: number) => void) | undefined }) {
  const { data, error } = useQuery(FEED, { variables: { me, before } })
  const [empty, setEmpty] = useState(false)
  useEffect(() => setEmpty(data?.post.length === 0), [data])
  if (error) return <p role="alert">{error.message}</p>
  if (!data) return <p>Loading…</p>
  return (
    <>
      {data.post.map((post) => (
        <PostCard key={post.id} me={me} post={post} />
      ))}
      {empty && before === FROM_THE_TOP && <p>Follow someone to see their photos.</p>}
      {next && (data.post.length === PAGE ? <button onClick={() => next(data.post[PAGE - 1].id)}>Older posts</button> : <p className="end">That is all.</p>)}
    </>
  )
}
