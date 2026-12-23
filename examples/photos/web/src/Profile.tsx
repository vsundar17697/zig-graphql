import { useMutation, useQuery } from "@apollo/client/react"
import { useState } from "react"
import { Grid } from "./Explore.tsx"
import { EDIT_PROFILE, FOLLOW, PROFILE, UNFOLLOW, type Person } from "./operations.ts"

export function Profile({ me, username }: { me: string; username: string }) {
  const { data, error, refetch } = useQuery(PROFILE, { variables: { me, username } })
  const [follow] = useMutation(FOLLOW)
  const [unfollow] = useMutation(UNFOLLOW)
  const [editing, setEditing] = useState(false)
  if (error) return <p role="alert">{error.message}</p>
  if (!data) return <p>Loading…</p>
  const person = data.person[0]
  if (!person) return <p>Nobody has that name.</p>
  const own = person.id === me
  const mine = person.followers[0]
  const state = !mine ? (person.private ? "Ask to follow" : "Follow") : mine.accepted ? "Unfollow" : "Requested"
  const sees = own || !person.private || mine?.accepted === true
  return (
    <section aria-label="Profile">
      <h1>{person.name}</h1>
      <p className="bio">{person.bio}</p>
      <p className="counts">
        {sees && `${person.posts_aggregate.aggregate.count} posts · `}
        {person.followers_aggregate.aggregate.count} followers · {person.following_aggregate.aggregate.count} following
      </p>
      {own ? (
        <button onClick={() => setEditing(!editing)}>Edit profile</button>
      ) : (
        <>
          <button
            onClick={async () => {
              if (mine) await unfollow({ variables: { follower: me, followee: person.id } })
              else await follow({ variables: { who: person.id } })
              await refetch()
            }}
          >
            {state}
          </button>{" "}
          <a href={`#/messages/${person.username}`}>Message</a>
        </>
      )}
      {editing && <Edit person={person} done={() => setEditing(false)} />}
      {sees ? <Grid key={state} where={{ author_id: { _eq: person.id } }} none="No posts yet." /> : <p>This account is private.</p>}
    </section>
  )
}

function Edit({ person, done }: { person: Person; done: () => void }) {
  const [set, change] = useState({ name: person.name, bio: person.bio, private: person.private })
  const [save, saving] = useMutation(EDIT_PROFILE)
  return (
    <form
      onSubmit={(event) => {
        event.preventDefault()
        void save({ variables: { me: person.id, set } }).then(done, () => {})
      }}
    >
      <label>Name <input value={set.name} onChange={(event) => change({ ...set, name: event.target.value })} /></label>
      <label>About <input value={set.bio} onChange={(event) => change({ ...set, bio: event.target.value })} /></label>
      <label><input type="checkbox" checked={set.private} onChange={(event) => change({ ...set, private: event.target.checked })} /> Private account</label>
      <button>Save profile</button>
      {saving.error && <p role="alert">{saving.error.message}</p>}
    </form>
  )
}
