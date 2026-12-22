/** A string, or a number outside one. */
const TOKEN = /("[^"\\]*(?:\\.[^"\\]*)*")|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?/g

/** Whether a double holds the number as written. */
export const exact = (source: string) => String(Number(source)) === source

/**
 * JSON.parse, except that a number a double would round or respell (a bigint
 * past 2^53, a numeric's trailing zeros) arrives as the string of its digits,
 * which pg-gql accepts back for those types.
 */
export function parseJsonExact(text: string): unknown {
  return JSON.parse(
    text.replace(TOKEN, (token, quoted: string | undefined) =>
      quoted !== undefined || exact(token) ? token : `"${token}"`,
    ),
  )
}

/** Whether JSON holds a number that would not survive a double. */
export function hasInexactNumber(text: string): boolean {
  return [...text.matchAll(TOKEN)].some(([token, quoted]) => quoted === undefined && !exact(token))
}
