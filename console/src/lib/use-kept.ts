import { useState } from "react"

/** State that outlives its page, until the browser tab is closed. */
export function useKept(name: string, initial: string): [string, (value: string) => void] {
  const key = `pg-gql-console.${name}`
  const [value, setValue] = useState(() => sessionStorage.getItem(key) ?? initial)
  return [
    value,
    (next) => {
      setValue(next)
      sessionStorage.setItem(key, next)
    },
  ]
}
