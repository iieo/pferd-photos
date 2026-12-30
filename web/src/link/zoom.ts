export interface View {
  scale: number
  x: number
  y: number
}

interface Area {
  width: number
  height: number
}

export const LARGEST = 8
export const RESTING: View = { scale: 1, x: 0, y: 0 }

/** Keeps the picture on the screen. `shown` is its size at scale 1, positions are measured
 * from the centre. */
export function clamp(view: View, stage: Area, shown: Area): View {
  const scale = Math.min(LARGEST, Math.max(1, view.scale))
  const limit = (outer: number, inner: number) => Math.max(0, (inner * scale - outer) / 2)
  const [x, y] = [limit(stage.width, shown.width), limit(stage.height, shown.height)]
  return {
    scale,
    x: Math.min(x, Math.max(-x, view.x)) + 0,
    y: Math.min(y, Math.max(-y, view.y)) + 0,
  }
}

/** Zooms so that the point under the finger or pointer stays where it is. */
export function zoomAt(view: View, scale: number, point: { x: number; y: number }): View {
  const factor = Math.min(LARGEST, Math.max(1, scale)) / view.scale
  return {
    scale: view.scale * factor,
    x: point.x - (point.x - view.x) * factor,
    y: point.y - (point.y - view.y) * factor,
  }
}

/** Size of a picture that is fitted into the stage. */
export function fit(stage: Area, picture: Area): Area {
  if (!picture.width || !picture.height) return stage
  const scale = Math.min(stage.width / picture.width, stage.height / picture.height)
  return { width: picture.width * scale, height: picture.height * scale }
}
