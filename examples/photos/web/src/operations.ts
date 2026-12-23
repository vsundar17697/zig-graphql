import { gql, type TypedDocumentNode } from "@apollo/client"

export interface Person { id: string; username: string; name: string; bio: string; private: boolean }
export interface Comment { id: number; body: string; author: Pick<Person, "id" | "username"> }
export interface Post {
  id: number
  caption: string
  headline: string
  author: Pick<Person, "id" | "username">
  photos: { post_id: number; position: number; image: string; alt: string }[]
  likes_aggregate: { aggregate: { count: number } }
  comments_aggregate: { aggregate: { count: number } }
  mine: { post_id: number; person_id: string }[]
}
export interface Notification {
  id: number
  kind: "follow" | "request" | "accept" | "like" | "comment"
  seen: boolean
  actor: Pick<Person, "id" | "username">
  post: { id: number; headline: string } | null
}
export interface Message { id: number; sender_id: string; recipient_id: string; body: string }
type Count = { aggregate: { count: number } }
type None = Record<string, never>

const POST = gql`
  fragment PostParts on post {
    id
    caption
    headline
    author { id username }
    photos(order_by: { position: asc }) { post_id position image alt }
    likes_aggregate { aggregate { count } }
    comments_aggregate { aggregate { count } }
    mine: likes(where: { person_id: { _eq: $me } }) { post_id person_id }
  }
`

// ---- Reads

export const ME: TypedDocumentNode<{ person_by_pk: Person | null }, { me: string }> = gql`
  query Me($me: String!) { person_by_pk(id: $me) { id username name bio private } }
`
export const FEED: TypedDocumentNode<{ post: Post[] }, { me: string; before: number }> = gql`
  query Feed($me: String!, $before: Int!) {
    post(
      where: {
        id: { _lt: $before }
        _or: [{ author_id: { _eq: $me } }, { author: { followers: { follower_id: { _eq: $me }, accepted: { _eq: true } } } }]
      }
      order_by: { id: desc }
      limit: 3
    ) { ...PostParts }
  }
  ${POST}
`
export const ONE_POST: TypedDocumentNode<{ post_by_pk: Post | null }, { me: string; id: number }> = gql`
  query OnePost($me: String!, $id: Int!) { post_by_pk(id: $id) { ...PostParts } }
  ${POST}
`
export const EXPLORE: TypedDocumentNode<
  { post: Pick<Post, "id" | "headline" | "photos" | "likes_aggregate">[] },
  { where: Record<string, unknown> }
> = gql`
  query Explore($where: post_bool_exp!) {
    post(where: $where, order_by: [{ likes_aggregate: { count: desc } }, { id: desc }], limit: 12) {
      id
      headline
      photos(where: { position: { _eq: 0 } }) { post_id position image alt }
      likes_aggregate { aggregate { count } }
    }
  }
`
export const PROFILE: TypedDocumentNode<
  {
    person: (Person & {
      posts_aggregate: Count
      followers_aggregate: Count
      following_aggregate: Count
      followers: { follower_id: string; followee_id: string; accepted: boolean }[]
    })[]
  },
  { me: string; username: string }
> = gql`
  query Profile($me: String!, $username: String!) {
    person(where: { username: { _eq: $username } }) {
      id username name bio private
      posts_aggregate { aggregate { count } }
      followers_aggregate(where: { accepted: { _eq: true } }) { aggregate { count } }
      following_aggregate(where: { accepted: { _eq: true } }) { aggregate { count } }
      followers(where: { follower_id: { _eq: $me } }) { follower_id followee_id accepted }
    }
  }
`
export const SEARCH: TypedDocumentNode<{ search_people: Pick<Person, "id" | "username" | "name">[] }, { text: string }> = gql`
  query Search($text: String!) { search_people(args: { query: $text }, limit: 8) { id username name } }
`

// ---- Writes

export const JOIN: TypedDocumentNode<{ insert_person_one: Person | null }, { username: string; name: string }> = gql`
  mutation Join($username: String!, $name: String!) {
    insert_person_one(object: { username: $username, name: $name }, on_conflict: { constraint: person_pkey, update_columns: [] }) {
      id username name bio private
    }
  }
`
export const SHARE: TypedDocumentNode<
  { insert_post_one: { id: number } },
  { caption: string; photos: { position: number; image: string; alt: string }[] }
> = gql`
  mutation Share($caption: String!, $photos: [photo_insert_input!]!) {
    insert_post_one(object: { caption: $caption, photos: { data: $photos } }) { id }
  }
`
export const RECAPTION: TypedDocumentNode<{ update_post_by_pk: { id: number } | null }, { id: number; caption: string }> = gql`
  mutation Recaption($id: Int!, $caption: String!) {
    update_post_by_pk(pk_columns: { id: $id }, _set: { caption: $caption }) { id }
  }
`
export const REMOVE_POST: TypedDocumentNode<{ delete_post_by_pk: { id: number } | null }, { id: number }> = gql`
  mutation RemovePost($id: Int!) { delete_post_by_pk(id: $id) { id } }
`
export const LIKE: TypedDocumentNode<{ insert_reaction_one: { post_id: number } | null }, { id: number }> = gql`
  mutation Like($id: Int!) {
    insert_reaction_one(object: { post_id: $id }, on_conflict: { constraint: reaction_pkey, update_columns: [] }) { post_id person_id }
  }
`
export const UNLIKE: TypedDocumentNode<{ delete_reaction_by_pk: { post_id: number } | null }, { id: number; me: string }> = gql`
  mutation Unlike($id: Int!, $me: String!) { delete_reaction_by_pk(post_id: $id, person_id: $me) { post_id person_id } }
`
export const SAY: TypedDocumentNode<{ insert_comment_one: { id: number } }, { id: number; body: string }> = gql`
  mutation Say($id: Int!, $body: String!) { insert_comment_one(object: { post_id: $id, body: $body }) { id } }
`
export const UNSAY: TypedDocumentNode<{ delete_comment_by_pk: { id: number } | null }, { id: number }> = gql`
  mutation Unsay($id: Int!) { delete_comment_by_pk(id: $id) { id } }
`
export const FOLLOW: TypedDocumentNode<{ insert_follow_one: { accepted: boolean } }, { who: string }> = gql`
  mutation Follow($who: String!) { insert_follow_one(object: { followee_id: $who }) { follower_id followee_id accepted } }
`
export const UNFOLLOW: TypedDocumentNode<{ delete_follow_by_pk: { followee_id: string } | null }, { follower: string; followee: string }> = gql`
  mutation Unfollow($follower: String!, $followee: String!) {
    delete_follow_by_pk(follower_id: $follower, followee_id: $followee) { follower_id followee_id }
  }
`
export const ACCEPT: TypedDocumentNode<{ update_follow_by_pk: { accepted: boolean } | null }, { me: string; who: string }> = gql`
  mutation Accept($me: String!, $who: String!) {
    update_follow_by_pk(pk_columns: { follower_id: $who, followee_id: $me }, _set: { accepted: true }) { follower_id followee_id accepted }
  }
`
export const EDIT_PROFILE: TypedDocumentNode<{ update_person_by_pk: Person }, { me: string; set: Pick<Person, "name" | "bio" | "private"> }> = gql`
  mutation EditProfile($me: String!, $set: person_set_input!) {
    update_person_by_pk(pk_columns: { id: $me }, _set: $set) { id username name bio private }
  }
`
export const SEND: TypedDocumentNode<{ insert_message_one: { id: number } }, { to: string; body: string }> = gql`
  mutation Send($to: String!, $body: String!) { insert_message_one(object: { recipient_id: $to, body: $body }) { id } }
`
export const SEEN: TypedDocumentNode<{ update_notification: { affected_rows: number } }, None> = gql`
  mutation Seen { update_notification(where: { seen: { _eq: false } }, _set: { seen: true }) { affected_rows } }
`

// ---- What is told as it happens

export const NEWEST: TypedDocumentNode<{ post: { id: number }[] }, { me: string }> = gql`
  subscription Newest($me: String!) {
    post(
      where: { author: { followers: { follower_id: { _eq: $me }, accepted: { _eq: true } } } }
      order_by: { id: desc }
      limit: 1
    ) { id }
  }
`
export const NOTIFICATIONS: TypedDocumentNode<{ notification: Notification[] }, None> = gql`
  subscription Notifications {
    notification(order_by: { id: desc }, limit: 20) { id kind seen actor { id username } post { id headline } }
  }
`
export const TALK: TypedDocumentNode<{ comment: Comment[] }, { id: number }> = gql`
  subscription Talk($id: Int!) { comment(where: { post_id: { _eq: $id } }, order_by: { id: asc }) { id body author { id username } } }
`
export const LIKES: TypedDocumentNode<{ reaction_aggregate: Count }, { id: number }> = gql`
  subscription Likes($id: Int!) { reaction_aggregate(where: { post_id: { _eq: $id } }) { aggregate { count } } }
`
export const MESSAGES: TypedDocumentNode<{ message_stream: Message[] }, { with: string }> = gql`
  subscription Messages($with: String!) {
    message_stream(
      batch_size: 50
      cursor: { initial_value: { id: 0 }, ordering: ASC }
      where: { _or: [{ sender_id: { _eq: $with } }, { recipient_id: { _eq: $with } }] }
    ) { id sender_id recipient_id body }
  }
`
