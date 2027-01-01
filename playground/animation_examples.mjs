// The programs of the playground's Example menu. The first is the one the page
// opens with. squiggle_test.mjs compiles each text example and makes the edit that
// the first one's comment proposes.
export const TEXT_EXAMPLES = {
  effects: `-- A function's type lists its effects in angle brackets.
-- \`report\` lists <Stdout>, so it may print. \`total\` may not.
-- Press Run. Then delete the \`--\` in \`total\`. The compiler rejects the program,
-- because \`total\` does not list <Stdout>.

data Expense = Expense { item : String, amount : Int }

total : List Expense -> Int
total expenses =
  --println "adding up \\{length expenses} expenses"
  sum (map (e => e.amount) expenses)

report : List Expense -> <Stdout> Unit
report expenses =
  each (e => println "\\{e.item}: \\{e.amount}") expenses
  println "total: \\{total expenses}"

main = report [
  Expense { item = "coffee", amount = 4 },
  Expense { item = "train", amount = 32 },
  Expense { item = "lunch", amount = 11 },
]
`,
  hello: `-- Medaka playground: edit this program and press Run.

main =
  println (sum [1, 2, 3, 4, 5])
  println (map (x => x * 2) [1, 2, 3, 4, 5])
  println "hello from Medaka!"
`,
  shapes: `-- Areas of circles and rectangles, by pattern matching
data Shape = Circle Float | Rect Float Float

area : Shape -> Float
area (Circle r) = 3.14159 * r * r
area (Rect w h) = w * h

main =
  let shapes = [Circle 1.0, Rect 3.0 4.0]
  println "areas: \\{map area shapes}"
`,
  pipeline: `-- Fibonacci numbers, then \`filter\` and \`fold\` over the list
fib : Int -> Int
fib 0 = 0
fib 1 = 1
fib n = fib (n - 1) + fib (n - 2)

main =
  let fibs = map fib [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
  let evens = filter (x => x % 2 == 0) fibs
  let total = fold (acc x => acc + x) 0 fibs
  println "fibs: \\{fibs}"
  println "even fibs: \\{evens}"
  println "sum: \\{total}"
`,
};

export const ANIMATION_EXAMPLES = {
  cube: `-- Eight vertices and twelve edges, rotated before perspective projection.
import animation.{animateWith, Frame}
import graphics.{Color(..), Picture(..), Point(..), Shape(..)}

data Vec3 = Vec3 Float Float Float

data Projection = Projection {
  angle : Float,
  tilt : Float,
  size : Float,
}

project : Projection -> Vec3 -> Point
project settings (Vec3 x y z) =
  let angle = settings.angle
  let tilt = settings.tilt
  let size = settings.size
  let roll = 0.12
  let cameraDistance = 8.0
  let rx = x * cos angle + z * sin angle
  let rz = z * cos angle - x * sin angle
  let ry = y * cos tilt - rz * sin tilt
  let depth = y * sin tilt + rz * cos tilt
  let sx = rx * cos roll - ry * sin roll
  let sy = rx * sin roll + ry * cos roll
  let scale = size * cameraDistance / (cameraDistance + depth)
  Point { x = sx * scale, y = sy * scale }

scene : Frame -> Picture
scene frame =
  let offset =
    if frame.pointer.inside then frame.pointer.x * 0.01 else 0.0
  let angle = 0.7 + frame.elapsed * 0.7 + offset
  let tilt = 0.55 + frame.elapsed * 0.25
  let size = min frame.width frame.height * 0.2
  let projection = Projection {
    angle = angle,
    tilt = tilt,
    size = size,
  }
  let toScreen = project projection
  let a = toScreen (Vec3 -1.0 -1.0 -1.0)
  let b = toScreen (Vec3 1.0 -1.0 -1.0)
  let c = toScreen (Vec3 1.0 1.0 -1.0)
  let d = toScreen (Vec3 -1.0 1.0 -1.0)
  let e = toScreen (Vec3 -1.0 -1.0 1.0)
  let f = toScreen (Vec3 1.0 -1.0 1.0)
  let g = toScreen (Vec3 1.0 1.0 1.0)
  let h = toScreen (Vec3 -1.0 1.0 1.0)
  let ink = Color { red = 0.3, green = 0.85, blue = 1.0, alpha = 1.0 }
  let background = Color {
    red = 0.025,
    green = 0.035,
    blue = 0.07,
    alpha = 1.0,
  }
  Picture {
    background = background,
    shapes = [
      Line ink 2.0 a b,
      Line ink 2.0 b c,
      Line ink 2.0 c d,
      Line ink 2.0 d a,
      Line ink 2.0 e f,
      Line ink 2.0 f g,
      Line ink 2.0 g h,
      Line ink 2.0 h e,
      Line ink 2.0 a e,
      Line ink 2.0 b f,
      Line ink 2.0 c g,
      Line ink 2.0 d h,
    ],
  }

main = animateWith scene
`,
  lissajous: `-- A closed curve sampled at 96 evenly spaced parameter values.
import animation.{animateWith, Frame}
import graphics.{Color(..), Picture(..), Point(..), Shape(..)}

sampleCount : Int
sampleCount = 96

curveColor : Color
curveColor = Color { red = 0.95, green = 0.45, blue = 0.7, alpha = 1.0 }

markerColor : Color
markerColor = Color { red = 1.0, green = 0.9, blue = 0.6, alpha = 1.0 }

angleStep : Float
angleStep = 2.0 * pi / intToFloat sampleCount

sample : Frame -> Float -> Point
sample frame u =
  Point {
    x = frame.width * 0.38 * sin (3.0 * u + frame.elapsed),
    y = frame.height * 0.38 * sin (2.0 * u),
  }

segment : Frame -> Int -> Shape
segment frame index =
  let u = intToFloat index * angleStep
  let v = intToFloat (index + 1) * angleStep
  Line curveColor 2.0 (sample frame u) (sample frame v)

scene : Frame -> Picture
scene frame =
  let lastIndex = sampleCount - 1
  let background = Color { red = 0.04, green = 0.025, blue = 0.06, alpha = 1.0 }
  let marker = sample frame frame.elapsed
  Picture {
    background = background,
    shapes = map (segment frame) [0..=lastIndex]
      ++ [Circle markerColor marker 5.0],
  }

main = animateWith scene
`,
  balls: `-- Deterministic wall bounces. Hold the primary pointer to pull the balls.
import animation.{Frame, Simulation, simulation, runSimulation}
import graphics.{Color(..), Picture(..), Point(..), Shape(..)}

data Ball = Ball {
  x : Float,
  y : Float,
  vx : Float,
  vy : Float,
  radius : Float,
  color : Color,
}

blue : Color
blue = Color { red = 0.3, green = 0.85, blue = 1.0, alpha = 1.0 }

orange : Color
orange = Color { red = 1.0, green = 0.55, blue = 0.3, alpha = 1.0 }

green : Color
green = Color { red = 0.65, green = 1.0, blue = 0.45, alpha = 1.0 }

initial : List Ball
initial = [
  Ball {
    x = -90.0,
    y = 45.0,
    vx = 110.0,
    vy = 75.0,
    radius = 14.0,
    color = blue,
  },
  Ball {
    x = 65.0,
    y = -30.0,
    vx = -85.0,
    vy = 120.0,
    radius = 20.0,
    color = orange,
  },
  Ball {
    x = 0.0,
    y = 0.0,
    vx = 65.0,
    vy = -95.0,
    radius = 11.0,
    color = green,
  },
]

stepBall : Frame -> Ball -> Ball
stepBall frame ball =
  let dt = frame.delta
  let pulling = frame.pointer.inside && frame.pointer.down
  let ax = if pulling then (frame.pointer.x - ball.x) * 2.0 else 0.0
  let ay = if pulling then (frame.pointer.y - ball.y) * 2.0 else 0.0
  let vx = ball.vx + ax * dt
  let vy = ball.vy + ay * dt
  let x = ball.x + vx * dt
  let y = ball.y + vy * dt
  let limitX = max 0.0 (frame.width / 2.0 - ball.radius)
  let limitY = max 0.0 (frame.height / 2.0 - ball.radius)
  let nextX = clamp (0.0 - limitX) limitX x
  let nextY = clamp (0.0 - limitY) limitY y
  let nextVx =
    if x > limitX then 0.0 - abs vx
    else if x < -limitX then abs vx
    else vx
  let nextVy =
    if y > limitY then 0.0 - abs vy
    else if y < -limitY then abs vy
    else vy
  { ball | x = nextX, y = nextY, vx = nextVx, vy = nextVy }

update : Frame -> List Ball -> List Ball
update frame balls = map (stepBall frame) balls

drawBall : Ball -> Shape
drawBall ball = Circle ball.color (Point { x = ball.x, y = ball.y }) ball.radius

view : Frame -> List Ball -> Picture
view _ balls =
  let background = Color { red = 0.025, green = 0.05, blue = 0.045, alpha = 1.0 }
  Picture {
    background = background,
    shapes = map drawBall balls,
  }

-- Keep this binding outside main so the model survives the next frame.
app : Simulation (List Ball)
app = simulation initial update view
main = runSimulation app
`,
};
