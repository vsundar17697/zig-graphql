import { useQuery } from "@apollo/client/react"
import { useDeferredValue, useState } from "react"
import { EXPLORE, SEARCH } from "./operations.ts"

/** The most liked first: of everyone, of one tag, or of one person. */
export function Grid({ where, none }: { where: Record<string, unknown>; none: string }) {
  const { data, error } = useQuery(EXPLORE, { variables: { where } })
  if (error) return <p role="alert">{error.message}</p>
  if (!data) return <p>Loading…</p>
  if (data.post.length === 0) return <p>{none}</p>
  return (
    <ul className="grid">
      {data.post.map((post) => (
        <li key={post.id}>
          <a href={`#/post/${post.id}`} title={post.headline}>
            {post.photos[0] && <img src={post.photos[0].image} alt={post.photos[0].alt} />}
            <span>{post.headline}</span> <span className="likes">{post.likes_aggregate.aggregate.count} likes</span>
          </a>
        </li>
      ))}
    </ul>
  )
}

export function Explore({ tag }: { tag: string }) {
  const [text, setText] = useState("")
  const wanted = useDeferredValue(text.trim())
  const { data } = useQuery(SEARCH, { variables: { text: wanted }, skip: wanted === "" })
  return (
    <section aria-label="Explore">
      <input type="search" aria-label="Search people" placeholder="Search people" value={text} onChange={(event) => setText(event.target.value)} />
      {wanted !== "" && (
        <ul className="people">
          {data?.search_people.map((person) => (
            <li key={person.id}><a href={`#/person/${person.username}`}>{person.username}</a> <span>{person.name}</span></li>
          ))}
        </ul>
      )}
      <h2>{tag ? `#${tag}` : "Most liked"}</h2>
      <Grid where={tag ? { tags: { tag: { _eq: tag } } } : {}} none="Nothing here yet." />
    </section>
  )
}
