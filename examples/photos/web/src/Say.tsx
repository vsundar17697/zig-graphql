import { useState } from "react"

/** One line to send. It empties at once, so the next can be typed, and gives the words back if they were not taken. */
export function Say({ label, most, send }: { label: string; most: number; send: (words: string) => Promise<unknown> }) {
  const [words, setWords] = useState("")
  const [problem, setProblem] = useState("")
  return (
    <form
      onSubmit={async (event) => {
        event.preventDefault()
        setWords("")
        setProblem("")
        try {
          await send(words)
        } catch (error) {
          setWords((typed) => typed || words)
          setProblem(String(error))
        }
      }}
    >
      <input aria-label={label} value={words} maxLength={most} onChange={(event) => setWords(event.target.value)} />
      <button disabled={!words.trim()}>Send</button>
      {problem && <p role="alert">{problem}</p>}
    </form>
  )
}
