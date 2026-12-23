import { useMutation } from "@apollo/client/react"
import { useState } from "react"
import { shrink } from "./images.ts"
import { SHARE } from "./operations.ts"

const MOST = 10

export function Share() {
  const [photos, setPhotos] = useState<{ image: string; alt: string }[]>([])
  const [caption, setCaption] = useState("")
  const [problem, setProblem] = useState("")
  const [share, sharing] = useMutation(SHARE)
  return (
    <form
      aria-label="Share"
      onSubmit={async (event) => {
        event.preventDefault()
        try {
          await share({ variables: { caption, photos: photos.map((photo, position) => ({ ...photo, position })) } })
          location.hash = "#/"
        } catch (error) {
          setProblem(String(error))
        }
      }}
    >
      <label>
        Photos{" "}
        <input
          type="file"
          accept="image/*"
          multiple
          onChange={async (event) => {
            try {
              const files = [...(event.target.files ?? [])].slice(0, MOST)
              setPhotos(await Promise.all(files.map(async (file) => ({ image: await shrink(file), alt: file.name.replace(/\.\w+$/, "") }))))
            } catch {
              setProblem("One of these is not a picture.")
            }
          }}
        />
      </label>
      <ul className="grid">{photos.map((photo, index) => <li key={index}><img src={photo.image} alt={photo.alt} /></li>)}</ul>
      <label>Caption <textarea value={caption} maxLength={2200} onChange={(event) => setCaption(event.target.value)} /></label>
      <button disabled={photos.length === 0 || sharing.loading}>Share</button>
      {problem && <p role="alert">{problem}</p>}
    </form>
  )
}
