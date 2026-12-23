import { useApolloClient, useMutation, useQuery, useSubscription } from "@apollo/client/react"
import { Fragment, useState } from "react"
import { LIKE, LIKES, ONE_POST, RECAPTION, REMOVE_POST, SAY, TALK, UNLIKE, UNSAY, type Post } from "./operations.ts"
import { Say } from "./Say.tsx"

/** A caption whose #tags lead to what else has them. */
function Caption({ text }: { text: string }) {
  return text.split(/(#\w+)/).map((part, index) =>
    index % 2 ? <a key={index} href={`#/explore/${part.slice(1).toLowerCase()}`}>{part}</a> : <Fragment key={index}>{part}</Fragment>,
  )
}

/** `likes` and `comments` are counts that are followed, where the page has them. */
export function PostCard({ me, post, likes, comments }: { me: string; post: Post; likes?: number | undefined; comments?: number | undefined }) {
  const client = useApolloClient()
  const [shown, setShown] = useState(0)
  const [error, setError] = useState("")
  const liked = post.mine.length > 0
  const photo = post.photos[shown]

  async function toggle() {
    try {
      if (liked) await client.mutate({ mutation: UNLIKE, variables: { id: post.id, me } })
      else await client.mutate({ mutation: LIKE, variables: { id: post.id } })
      // Read again rather than counted here: others like it too.
      await client.query({ query: ONE_POST, variables: { me, id: post.id }, fetchPolicy: "network-only" })
    } catch (problem) {
      setError(String(problem))
    }
  }

  return (
    <article aria-label={post.headline}>
      <header><a href={`#/person/${post.author.username}`}>{post.author.username}</a></header>
      {photo && <img src={photo.image} alt={photo.alt} />}
      {post.photos.length > 1 && (
        <div className="turn">
          <button disabled={shown === 0} onClick={() => setShown(shown - 1)}>Previous</button>
          <span>{shown + 1} of {post.photos.length}</span>
          <button disabled={shown === post.photos.length - 1} onClick={() => setShown(shown + 1)}>Next</button>
        </div>
      )}
      <p className="caption"><Caption text={post.caption} /></p>
      <footer>
        <button aria-pressed={liked} onClick={() => void toggle()}>{liked ? "♥ Liked" : "♡ Like"}</button>
        <span className="likes">{likes ?? post.likes_aggregate.aggregate.count} likes</span>
        <a href={`#/post/${post.id}`}>{comments ?? post.comments_aggregate.aggregate.count} comments</a>
      </footer>
      {error && <p role="alert">{error}</p>}
    </article>
  )
}

export function PostPage({ me, id }: { me: string; id: number }) {
  const { data, error, refetch } = useQuery(ONE_POST, { variables: { me, id } })
  const { data: talk } = useSubscription(TALK, { variables: { id } })
  const { data: likes } = useSubscription(LIKES, { variables: { id } })
  const [say] = useMutation(SAY)
  const [unsay] = useMutation(UNSAY)
  const [recaption] = useMutation(RECAPTION)
  const [remove] = useMutation(REMOVE_POST)
  const [caption, setCaption] = useState<string>()
  if (error) return <p role="alert">{error.message}</p>
  if (!data) return <p>Loading…</p>
  const post = data.post_by_pk
  if (!post) return <p>This post is not here, or not for you.</p>
  const own = post.author.id === me
  return (
    <section aria-label="Post">
      <PostCard me={me} post={post} likes={likes?.reaction_aggregate.aggregate.count} comments={talk?.comment.length} />
      {own && caption === undefined && (
        <div className="own">
          <button onClick={() => setCaption(post.caption)}>Edit caption</button>
          <button
            onClick={async () => {
              await remove({ variables: { id }, update: (cache) => cache.evict({ id: cache.identify({ __typename: "post", id }) }) })
              location.hash = "#/"
            }}
          >
            Delete post
          </button>
        </div>
      )}
      {caption !== undefined && (
        <form
          onSubmit={async (event) => {
            event.preventDefault()
            await recaption({ variables: { id, caption } })
            await refetch()
            setCaption(undefined)
          }}
        >
          <textarea aria-label="Caption" value={caption} onChange={(event) => setCaption(event.target.value)} />
          <button>Save caption</button>
        </form>
      )}
      <ul className="comments">
        {talk?.comment.map((comment) => (
          <li key={comment.id}>
            <a href={`#/person/${comment.author.username}`}>{comment.author.username}</a> <span>{comment.body}</span>
            {(own || comment.author.id === me) && <button onClick={() => void unsay({ variables: { id: comment.id } })}>Delete</button>}
          </li>
        ))}
      </ul>
      <Say label="Comment" most={500} send={(body) => say({ variables: { id, body } })} />
    </section>
  )
}
