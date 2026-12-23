const LARGEST = 480
// Ten of them fit in one request, whose limit is 1 MB unless the server is told otherwise.
const MOST = 90_000

/** The picture as a small JPEG in a data URL, however large the file was. */
export async function shrink(file: File): Promise<string> {
  const address = URL.createObjectURL(file)
  try {
    const picture = new Image()
    picture.src = address
    await picture.decode()
    const scale = Math.min(1, LARGEST / Math.max(picture.naturalWidth, picture.naturalHeight))
    const canvas = document.createElement("canvas")
    canvas.width = Math.round(picture.naturalWidth * scale)
    canvas.height = Math.round(picture.naturalHeight * scale)
    canvas.getContext("2d")!.drawImage(picture, 0, 0, canvas.width, canvas.height)
    let image = ""
    for (const quality of [0.8, 0.6, 0.4, 0.2]) {
      image = canvas.toDataURL("image/jpeg", quality)
      if (image.length <= MOST) break
    }
    return image
  } finally {
    URL.revokeObjectURL(address)
  }
}
