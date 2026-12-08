-- Goo Ripples: Node script for Rive.
--
-- Setup
--   1. In the Assets panel click +, choose Script, and pick the type "Shader" (it is called
--      "WGSL Shader" in some versions, and it is NOT "Blank"). Name it exactly
--      GooRipplesShader and paste in GooRipples.wgsl. Don't paste the WGSL into a Blank
--      script: Blank scripts expect Luau.
--   2. Create a script of type "Node" and paste this file in.
--   3. Add the Node script to your scene on a Node placed at the top-left corner of the
--      area you want covered, and set the width / height inputs to that area's size.
--      Put it ABOVE the things you want the water to sit over (top of the draw order).
--   4. Select Shader Targets for the runtimes you ship to (file-level option in the
--      Inspector when nothing is selected).
--
-- Pointer events: this script only WATCHES the pointer. It never calls event:hit(), so
-- every event keeps travelling to the hit targets, listeners and buttons underneath it.

local MAXC = 24            -- click ring slots (must match the shader)
local MAXT = 128           -- trail points (must match the shader)
local STEP = 1 / 240       -- the boat is simulated in small fixed steps
local STMAX = 4            -- highest wake strength the trail can carry (must match the shader)

-- Dust particles (drawn under the water, pushed away by the boat)
local NPART = 500           -- how many specks
local P_MIN_R = 1.3         -- smallest speck radius (px)
local P_MAX_R = 4.5         -- largest speck radius (px), front layer
local P_SIZE_BIAS = 2.4     -- >1 makes most specks small, a few large
local P_OPACITY = 0.45      -- max opacity of a speck (0..1)
local P_LAYERS = 6          -- depth layers (1 = flat, more = more parallax)
local P_DEEPEST = 0.3       -- how strongly the BACK layer reacts (front layer = 1.0)
local P_DEEP_FADE = 0.35    -- opacity of the back layer relative to the front
local P_DEEP_SMALL = 0.6    -- size of the back layer relative to the front
local P_PUSH_IDLE = 22      -- push radius when the boat is still (px, front layer)
local P_PUSH_FAST = 47      -- push radius at full speed (px, front layer)
local P_STIFF = 0.10        -- hard snap of the distance constraint (0 = never teleports)
local P_ACCEL = 30          -- soft shove: builds outward velocity gradually (px/s^2 per px of overlap)
local P_EASE_IN = 8         -- how fast the push ramps up (lower = gentler start)
local P_FLING = 0.24         -- extra outward velocity picked up when pushed
local P_DAMP = 2.2          -- velocity damping, front layer (back layers settle faster)
local P_HOME = 0.35         -- how strongly specks drift back to where they started
local P_DRIFT = 5           -- gentle ambient wander (px/s)
local P_CLICK_R = 150       -- click shove radius (px)
local P_CLICK_V = 260       -- click shove speed (px/s, front layer)
local P_SLOSH = 0           -- how far the whole-surface slosh slides the dust (parallax)
local P_COLOR = { 225, 210, 175 } -- dust tint (r, g, b, 0..255)

-- Byte layout of the uniform buffer (must match `struct Uniforms` in the shader).
-- WGSL rules: vec2 aligns to 8, vec4 and array elements to 16.
local UBO_SIZE = 2480
local OFF_RES = 0          -- vec2  res
local OFF_TIME = 8         -- f32   time
local OFF_SHOWBG = 12      -- f32   showBg
local OFF_SLOSH = 16       -- vec4  slosh
local OFF_HEAD = 32        -- vec4  head (x, y, strength, unused)
local OFF_CLICKS = 48      -- 24 x vec4  (x, y, start time, strength)
local OFF_PT = 432         -- 128 x vec4 (x, y, spawn time, arc + strength)

type Spring = {
  axis: number, -- 1 = x, 2 = y
  w: number,    -- angular frequency
  z: number,    -- damping (low = a little bounce)
  amp: number,  -- push from a full-speed swipe
  x: number,
  v: number,
}

type GooRipples = {
  -- Script inputs (editor sidebar / data binding)
  width: Input<number>,
  height: Input<number>,
  renderScale: Input<number>, -- 1 = full resolution, 2 = half resolution (cheaper, softer)
  showBackground: Input<boolean>,
  hoverStrength: Input<number>, -- wake strength while just hovering (0 to 4, 1 = the original look)
  dragStrength: Input<number>,  -- wake strength while the button is held / finger is down (0 to 4)

  -- Diagnostics (each message is logged once to the Console)
  ctx: Context?,
  loggedDraw: boolean,
  loggedMove: boolean,
  loggedDown: boolean,

  -- GPU objects
  canvas: GPUCanvas?,
  pipeline: GPUPipeline?,
  bindGroup: GPUBindGroup?,
  ubo: GPUBuffer?,
  data: buffer?,
  sampler: ImageSampler?,
  cw: number, -- canvas size in pixels (width / renderScale)
  ch: number,

  -- Clock and fixed-step accumulator
  time: number,
  acc: number,

  -- Pointer and boat
  hasPointer: boolean,
  boatReady: boolean,
  curX: number,
  curY: number,
  tx: number,
  ty: number,
  bx: number,
  by: number,
  bvx: number,
  bvy: number,
  spf: number,
  headS: number,
  lastPx: number,
  lastPy: number,
  moving: boolean,
  pathLen: number,
  pressed: boolean, -- button held or finger down
  pressK: number,   -- 0 = hovering, 1 = pressing (eased, so the wake swells instead of jumping)

  -- Trail points (ring buffer; ptHead is the newest slot)
  ptX: { number },
  ptY: { number },
  ptT: { number },
  ptW: { number },
  ptHead: number,

  -- Click rings (ring buffer)
  clX: { number },
  clY: { number },
  clT: { number },
  clW: { number },
  clIdx: number,

  -- Whole-surface slosh springs
  sl: { Spring },

  -- Dust particles
  pX: { number },
  pY: { number },
  pVX: { number },
  pVY: { number },
  pHX: { number },
  pHY: { number },
  pR: { number },
  pA: { number },
  pPh: { number },
  pAct: { number }, -- push activation 0..1 (eases the push in)
  pD: { number }, -- depth 0..1 (1 = front layer)
  dustPath: Path?,
  dustPaint: Paint?,
  dustM: Mat2D?,
}

-- Canvas size in pixels. The shader always works in the full width x height space (the
-- "design" size), so a smaller canvas just means fewer pixels are shaded.
local function canvasSize(self: GooRipples): (number, number)
  local s = math.max(1, self.renderScale)
  return math.max(1, math.floor(self.width / s)), math.max(1, math.floor(self.height / s))
end

local function clamp(v: number, lo: number, hi: number): number
  return math.max(lo, math.min(hi, v))
end

local function smooth01(a: number, b: number, x: number): number
  local k = clamp((x - a) / (b - a), 0, 1)
  return k * k * (3 - 2 * k)
end

-- Newest point goes in the next slot of the ring
local function pushPoint(self: GooRipples, x: number, y: number, t: number, w: number)
  self.ptHead = (self.ptHead + 1) % MAXT
  local i = self.ptHead + 1
  self.ptX[i] = x
  self.ptY[i] = y
  self.ptT[i] = t
  self.ptW[i] = w
end

-- Shove nearby specks outward from a click
local function shoveParticles(self: GooRipples, x: number, y: number)
  for i = 1, NPART do
    local dx = self.pX[i] - x
    local dy = self.pY[i] - y
    local d = math.sqrt(dx * dx + dy * dy) + 0.001
    if d < P_CLICK_R then
      local k = (1 - d / P_CLICK_R) * P_CLICK_V * self.pD[i] / d
      self.pVX[i] += dx * k
      self.pVY[i] += dy * k
    end
  end
end

-- Each click spawns 1-3 rings a little apart in time, each a bit weaker than the last
local function addClick(self: GooRipples, x: number, y: number)
  -- a small kick so the whole surface answers the disturbance
  for i, m in ipairs(self.sl) do
    local sign = if math.random() < 0.5 then -1 else 1
    m.v += sign * (if i % 2 == 1 then 0.9 else 0.7)
  end

  shoveParticles(self, x, y)

  local n = math.random(1, 3)
  local delay = 0
  for i = 0, n - 1 do
    local s = self.clIdx + 1
    self.clX[s] = x
    self.clY[s] = y
    self.clT[s] = self.time + delay
    self.clW[s] = 1 - 0.13 * i
    self.clIdx = (self.clIdx + 1) % MAXC
    delay += 0.10 + math.random() * 0.07
  end
end

local function stepSlosh(self: GooRipples, dt: number)
  local vn = {
    clamp(self.bvx / 1600, -1, 1),
    clamp(self.bvy / 1600, -1, 1),
  }
  for _, m in ipairs(self.sl) do
    local a = vn[m.axis] * m.amp * m.w * m.w - m.w * m.w * m.x - 2 * m.z * m.w * m.v
    m.v += a * dt
    m.x += m.v * dt
  end
end

-- Move every speck one step: ambient drift, distance constraint against the boat, damping
local function stepParticles(self: GooRipples, dt: number)
  local bx, by = self.bx, self.by
  local active = self.boatReady and self.hasPointer
  local reach = P_PUSH_IDLE + (P_PUSH_FAST - P_PUSH_IDLE) * clamp(self.spf / 600, 0, 1)
  local t = self.time
  for i = 1, NPART do
    local x, y = self.pX[i], self.pY[i]
    local vx, vy = self.pVX[i], self.pVY[i]
    local ph = self.pPh[i]
    local dep = self.pD[i]
    local damp = math.exp(-P_DAMP * (1.8 - 0.8 * dep) * dt) -- back layers settle faster
    local rx = dep -- reaction strength for this layer

    -- ambient wander + weak pull back home
    vx += (math.sin(t * 0.7 + ph) * P_DRIFT * dep + (self.pHX[i] - x) * P_HOME) * dt
    vy += (math.cos(t * 0.6 + ph * 1.7) * P_DRIFT * dep + (self.pHY[i] - y) * P_HOME) * dt

    -- distance constraint: a speck may not sit closer than `reach` to the boat
    if active then
      local dx = x - bx
      local dy = y - by
      local d = math.sqrt(dx * dx + dy * dy) + 0.001
      local r = reach * rx + self.pR[i]
      if d < r then
        -- ease in: the push ramps up from 0 instead of acting at full strength at once
        local act = math.min(1, self.pAct[i] + P_EASE_IN * dt)
        self.pAct[i] = act
        local nx, ny = dx / d, dy / d
        local pen = r - d
        local hard = pen * P_STIFF * rx * act -- small hard floor
        x += nx * hard
        y += ny * hard
        local a = pen * P_ACCEL * rx * act -- soft shove: builds velocity gradually
        vx += nx * a * dt + nx * hard * P_FLING + self.bvx * 0.002 * rx * act
        vy += ny * a * dt + ny * hard * P_FLING + self.bvy * 0.002 * rx * act
      else
        self.pAct[i] = math.max(0, self.pAct[i] - P_EASE_IN * dt)
      end
    else
      self.pAct[i] = 0
    end

    vx *= damp
    vy *= damp
    x += vx * dt
    y += vy * dt

    -- wrap around the area so the field never empties
    if x < -10 then x += self.width + 20 elseif x > self.width + 10 then x -= self.width + 20 end
    if y < -10 then y += self.height + 20 elseif y > self.height + 10 then y -= self.height + 20 end

    self.pX[i], self.pY[i] = x, y
    self.pVX[i], self.pVY[i] = vx, vy
  end
end

-- Put the boat under the pointer and start a fresh trail
local function teleport(self: GooRipples, x: number, y: number)
  self.tx = x
  self.ty = y
  self.bx = x
  self.by = y
  self.lastPx = x
  self.lastPy = y
  self.bvx = 0
  self.bvy = 0
  self.spf = 0
  self.headS = 0
  self.moving = false
  for i = 1, MAXT do
    self.ptT[i] = -1000
  end
  self.boatReady = true
end

function init(self: GooRipples, context: Context): boolean
  self.ctx = context
  for i = 1, NPART do
    local x = math.random() * self.width
    local y = math.random() * self.height
    self.pX[i], self.pY[i], self.pHX[i], self.pHY[i] = x, y, x, y
  end
  self.cw, self.ch = canvasSize(self)

  self.canvas = context:gpuCanvas({ width = self.cw, height = self.ch })
  local shader = context:shader('GooRipplesShader')

  local canvas = self.canvas
  if canvas and shader then
    -- Build into locals first: self.pipeline and self.ubo are optional fields, so the type
    -- checker won't accept them as plain values right after assigning.
    local pipeline = GPUPipeline.new({
      vertex = shader,
      fragment = shader,
      -- Positions come from vertex_index, so there is no vertex buffer.
      vertexLayout = {},
      colorTargets = { { format = canvas.format } },
    })
    local ubo = GPUBuffer.new({ size = UBO_SIZE, usage = 'uniform' })
    local bindGroup = GPUBindGroup.new({
      layout = pipeline:getBindGroupLayout(0),
      ubos = { { slot = 0, buffer = ubo } },
    })

    self.pipeline = pipeline
    self.ubo = ubo
    self.bindGroup = bindGroup
    print('GooRipples: init OK. canvas ' .. self.cw .. 'x' .. self.ch .. ', shader found')
  else
    print(
      'GooRipples: init FAILED. canvas created = '
        .. tostring(canvas ~= nil)
        .. ', shader asset named GooRipplesShader found = '
        .. tostring(shader ~= nil)
    )
  end

  -- Dust: one soft round paint and one unit-circle path, reused for every speck
  local k = 0.5523
  local dp = Path.new()
  dp:moveTo(Vector.xy(1, 0))
  dp:cubicTo(Vector.xy(1, k), Vector.xy(k, 1), Vector.xy(0, 1))
  dp:cubicTo(Vector.xy(-k, 1), Vector.xy(-1, k), Vector.xy(-1, 0))
  dp:cubicTo(Vector.xy(-1, -k), Vector.xy(-k, -1), Vector.xy(0, -1))
  dp:cubicTo(Vector.xy(k, -1), Vector.xy(1, -k), Vector.xy(1, 0))
  dp:close()
  self.dustPath = dp
  local c = P_COLOR
  self.dustPaint = Paint.with({
    style = 'fill',
    gradient = Gradient.radial(Vector.xy(0, 0), 1, {
      { position = 0, color = Color.rgba(c[1], c[2], c[3], 255) },
      { position = 0.55, color = Color.rgba(c[1], c[2], c[3], 200) },
      { position = 1, color = Color.rgba(c[1], c[2], c[3], 0) },
    }),
  })
  self.dustM = Mat2D.withScale(1, 1)

  self.data = buffer.create(UBO_SIZE)
  self.sampler = ImageSampler('clamp', 'clamp', 'bilinear')
  return true
end

function advance(self: GooRipples, seconds: number): boolean
  self.time += seconds
  local fdt = math.min(seconds, 0.05)

  -- Follow the size inputs
  if self.canvas then
    local w, h = canvasSize(self)
    if w ~= self.cw or h ~= self.ch then
      self.cw = w
      self.ch = h
      self.canvas:resize(w, h)
    end
  end

  if self.boatReady then
    self.acc += fdt
    while self.acc >= STEP do
      self.acc -= STEP

      -- Lightly smoothed cursor (hides event-timing noise)
      local follow = 1 - math.exp(-STEP * 30)
      self.tx += (self.curX - self.tx) * follow
      self.ty += (self.curY - self.ty) * follow

      -- Drag: damped spring toward the cursor (higher w = tighter, less lag)
      local w = 2 * math.pi * 3.2
      local z = 0.85
      self.bvx += (w * w * (self.tx - self.bx) - 2 * z * w * self.bvx) * STEP
      self.bvy += (w * w * (self.ty - self.by) - 2 * z * w * self.bvy) * STEP
      self.bx += self.bvx * STEP
      self.by += self.bvy * STEP

      -- Smoothed speed drives the blob and the trail
      local speed = math.sqrt(self.bvx * self.bvx + self.bvy * self.bvy)
      self.spf += (speed - self.spf) * (1 - math.exp(-STEP * 10))
      -- Press state eases over about 0.1 s, then scales the strength between hover and drag
      local pk = if self.pressed then 1 else 0
      self.pressK += (pk - self.pressK) * (1 - math.exp(-STEP * 12))
      local power = clamp(self.hoverStrength + (self.dragStrength - self.hoverStrength) * self.pressK, 0, STMAX)
      self.headS = math.min(1, 0.35 + self.spf / 800) * smooth01(8, 70, self.spf) * power -- can exceed 1 now

      -- Lay down trail points at an even spacing along the path
      if self.spf < 30 then
        self.lastPx = self.bx
        self.lastPy = self.by
        self.moving = false
      else
        if not self.moving then
          self.moving = true
          self.pathLen = math.random() * 4096 -- each stroke varies differently
        end
        local gap = math.min(14, math.max(6, self.spf * 0.02))
        local dx = self.bx - self.lastPx
        local dy = self.by - self.lastPy
        local dist = math.sqrt(dx * dx + dy * dy)
        while dist >= gap do
          local k = gap / dist
          self.lastPx += (self.bx - self.lastPx) * k
          self.lastPy += (self.by - self.lastPy) * k
          self.pathLen += gap
          -- Pack three things into one number: distance along the stroke (whole part, 2px steps,
          -- wraps at 4096px), and in the fraction the boat's speed (6 bits, 30px/s steps) and
          -- strength (7 bits, covering 0 to STMAX). Float32 holds this exactly.
          local arc2 = math.floor((self.pathLen % 4096) / 2)
          local stQ = math.min(127, math.floor(self.headS / STMAX * 127 + 0.5))
          local spdQ = math.min(63, math.floor(self.spf / 30 + 0.5))
          local packed = arc2 + (spdQ * 128 + stQ) / 8192
          pushPoint(self, self.lastPx, self.lastPy, self.time - self.acc, packed)
          dx = self.bx - self.lastPx
          dy = self.by - self.lastPy
          dist = math.sqrt(dx * dx + dy * dy)
        end
      end
    end
  end

  stepSlosh(self, math.min(fdt, 0.033))
  stepParticles(self, math.min(fdt, 0.033))
  return true
end

-- Fill the uniform buffer from the current state
local function upload(self: GooRipples)
  local b = self.data
  local ubo = self.ubo
  if not b or not ubo then
    return
  end

  buffer.writef32(b, OFF_RES, self.width) -- design size, not canvas pixels
  buffer.writef32(b, OFF_RES + 4, self.height)
  buffer.writef32(b, OFF_TIME, self.time)
  buffer.writef32(b, OFF_SHOWBG, if self.showBackground then 1 else 0)

  for i = 1, 4 do
    buffer.writef32(b, OFF_SLOSH + (i - 1) * 4, self.sl[i].x)
  end

  local strength = self.headS
  buffer.writef32(b, OFF_HEAD, self.bx)
  buffer.writef32(b, OFF_HEAD + 4, self.by)
  buffer.writef32(b, OFF_HEAD + 8, strength)
  buffer.writef32(b, OFF_HEAD + 12, 0)

  for i = 1, MAXC do
    local o = OFF_CLICKS + (i - 1) * 16
    buffer.writef32(b, o, self.clX[i])
    buffer.writef32(b, o + 4, self.clY[i])
    buffer.writef32(b, o + 8, self.clT[i])
    buffer.writef32(b, o + 12, self.clW[i])
  end

  -- Trail points, newest first
  for i = 0, MAXT - 1 do
    local slot = (self.ptHead - i) % MAXT + 1
    local o = OFF_PT + i * 16
    buffer.writef32(b, o, self.ptX[slot])
    buffer.writef32(b, o + 4, self.ptY[slot])
    buffer.writef32(b, o + 8, self.ptT[slot])
    buffer.writef32(b, o + 12, self.ptW[slot])
  end

  ubo:write(b)
end

-- Draw every speck with one shared path and paint
local function drawDust(self: GooRipples, renderer: Renderer)
  local dp, dpaint, dm = self.dustPath, self.dustPaint, self.dustM
  if dp and dpaint and dm then
    -- the whole-surface slosh slides the dust, the front layer the most (parallax)
    local sx = (self.sl[1].x + self.sl[2].x) * 40 * P_SLOSH
    local sy = (self.sl[3].x + self.sl[4].x) * 40 * P_SLOSH
    for i = 1, NPART do
      local r = self.pR[i]
      dm.xx = r
      dm.yy = r
      dm.tx = self.pX[i] + sx * self.pD[i]
      dm.ty = self.pY[i] + sy * self.pD[i]
      renderer:save()
      renderer:transform(dm)
      renderer:modulateOpacity(self.pA[i])
      renderer:drawPath(dp, dpaint)
      renderer:restore()
    end
  end
end

function draw(self: GooRipples, renderer: Renderer)
  local canvas = self.canvas
  local pipeline = self.pipeline
  local bindGroup = self.bindGroup
  if not canvas or not pipeline or not bindGroup then
    return
  end

  upload(self)
  if not self.loggedDraw then
    self.loggedDraw = true
    print('GooRipples: first draw, showBackground = ' .. tostring(self.showBackground))
  end

  -- Dust goes under the water (over it only when the built-in backdrop is on, or it would be hidden)
  if not self.showBackground then
    drawDust(self, renderer)
  end

  -- Render the shader into the GPU canvas (transparent where the water has no effect)
  local pass = canvas:beginRenderPass({
    color = {
      { loadOp = 'clear', storeOp = 'store', clearColor = { 0, 0, 0, 0 } },
    },
  })
  pass:setPipeline(pipeline)
  pass:setBindGroup(0, bindGroup)
  pass:draw(3)
  pass:finish()

  -- Composite it into the scene, scaled back up to the full width x height
  if self.sampler then
    renderer:save()
    renderer:transform(Mat2D.withScale(self.width / self.cw, self.height / self.ch))
    renderer:drawImage(canvas.image, self.sampler, 'srcOver', 1)
    renderer:restore()
  end

  if self.showBackground then
    drawDust(self, renderer)
  end
end

-- Pointer handling. These only observe: none of them call event:hit(), so every pointer
-- event keeps going to the hit targets and listeners underneath this script.
function pointerMove(self: GooRipples, event: PointerEvent)
  local x = event.position.x
  local y = event.position.y
  self.curX = x
  self.curY = y
  if not self.loggedMove then
    self.loggedMove = true
    print('GooRipples: first pointerMove at ' .. math.floor(x) .. ', ' .. math.floor(y))
  end
  if not self.boatReady or not self.hasPointer then
    teleport(self, x, y) -- first move, or pointer just came back in
  end
  self.hasPointer = true
end

function pointerDown(self: GooRipples, event: PointerEvent)
  local x = event.position.x
  local y = event.position.y
  if not self.loggedDown then
    self.loggedDown = true
    print('GooRipples: first pointerDown at ' .. math.floor(x) .. ', ' .. math.floor(y))
  end
  if not self.boatReady then
    self.curX = x
    self.curY = y
    teleport(self, x, y)
  end
  self.hasPointer = true
  self.pressed = true
  addClick(self, x, y)
end

function pointerUp(self: GooRipples, event: PointerEvent)
  self.pressed = false
end

function pointerExit(self: GooRipples, event: PointerEvent)
  self.hasPointer = false -- next move starts a fresh trail
  self.pressed = false
end

return function(): Node<GooRipples>
  -- Fresh state for every instance of the script
  local ptX: { number } = {}
  local ptY: { number } = {}
  local ptT: { number } = {}
  local ptW: { number } = {}
  for i = 1, MAXT do
    ptX[i] = 0
    ptY[i] = 0
    ptT[i] = -1000
    ptW[i] = 0
  end

  local clX: { number } = {}
  local clY: { number } = {}
  local clT: { number } = {}
  local clW: { number } = {}
  for i = 1, MAXC do
    clX[i] = 0
    clY[i] = 0
    clT[i] = -1000
    clW[i] = 0
  end

  -- Whole-surface slosh: two modes per axis.
  -- w = angular frequency, z = damping (low = a little bounce), amp = push at full speed.
  local sl: { Spring } = {
    { axis = 1, w = 2 * math.pi * 0.55, z = 0.10, amp = 0.55, x = 0, v = 0 },
    { axis = 1, w = 2 * math.pi * 0.95, z = 0.14, amp = 0.30, x = 0, v = 0 },
    { axis = 2, w = 2 * math.pi * 0.55, z = 0.10, amp = 0.55, x = 0, v = 0 },
    { axis = 2, w = 2 * math.pi * 0.95, z = 0.14, amp = 0.30, x = 0, v = 0 },
  }

  -- Dust field: scattered across the default area (re-scattered on first advance if the size differs)
  local pX: { number } = {}
  local pY: { number } = {}
  local pVX: { number } = {}
  local pVY: { number } = {}
  local pHX: { number } = {}
  local pHY: { number } = {}
  local pR: { number } = {}
  local pA: { number } = {}
  local pPh: { number } = {}
  local pD: { number } = {}
  local pAct: { number } = {}
  for i = 1, NPART do
    local x = math.random() * 800
    local y = math.random() * 600
    pX[i], pY[i], pHX[i], pHY[i] = x, y, x, y
    pVX[i], pVY[i] = 0, 0
    -- layer 0 = back ... P_LAYERS-1 = front; depth runs P_DEEPEST .. 1
    local layer = math.random(0, P_LAYERS - 1)
    local dep = if P_LAYERS > 1 then P_DEEPEST + (1 - P_DEEPEST) * layer / (P_LAYERS - 1) else 1
    pD[i] = dep
    pAct[i] = 0
    local size = P_MIN_R + (P_MAX_R - P_MIN_R) * math.random() ^ P_SIZE_BIAS
    pR[i] = size * (P_DEEP_SMALL + (1 - P_DEEP_SMALL) * (dep - P_DEEPEST) / math.max(1 - P_DEEPEST, 0.001))
    pA[i] = P_OPACITY * (0.35 + 0.65 * math.random())
      * (P_DEEP_FADE + (1 - P_DEEP_FADE) * (dep - P_DEEPEST) / math.max(1 - P_DEEPEST, 0.001))
    pPh[i] = math.random() * 6.283
  end

  return {
    -- Inputs
    width = 800,
    height = 600,
    renderScale = 1,
    showBackground = false, -- false = transparent overlay, true = draw the built-in backdrop
    hoverStrength = 1.0,    -- wake while hovering (1 = how it looked before)
    dragStrength = 2.0,     -- wake while click-dragging. Try 1.5 to 3. Max 4

    ctx = nil,
    loggedDraw = false,
    loggedMove = false,
    loggedDown = false,

    canvas = nil,
    pipeline = nil,
    bindGroup = nil,
    ubo = nil,
    data = nil,
    sampler = nil,
    cw = 800,
    ch = 600,

    time = 0,
    acc = 0,

    hasPointer = false,
    boatReady = false,
    curX = 0,
    curY = 0,
    tx = 0,
    ty = 0,
    bx = 0,
    by = 0,
    bvx = 0,
    bvy = 0,
    spf = 0,
    headS = 0,
    lastPx = 0,
    lastPy = 0,
    moving = false,
    pathLen = 0,
    pressed = false,
    pressK = 0,

    ptX = ptX,
    ptY = ptY,
    ptT = ptT,
    ptW = ptW,
    ptHead = -1,

    clX = clX,
    clY = clY,
    clT = clT,
    clW = clW,
    clIdx = 0,

    sl = sl,

    pX = pX,
    pY = pY,
    pVX = pVX,
    pVY = pVY,
    pHX = pHX,
    pHY = pHY,
    pR = pR,
    pA = pA,
    pPh = pPh,
    pD = pD,
    pAct = pAct,
    dustPath = nil,
    dustPaint = nil,
    dustM = nil,

    init = init,
    advance = advance,
    draw = draw,
    pointerMove = pointerMove,
    pointerDown = pointerDown,
    pointerUp = pointerUp,
    pointerExit = pointerExit,
  }
end