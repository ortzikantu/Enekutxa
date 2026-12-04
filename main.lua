-- ============================================================
-- 模拟交易所  v3.3
-- 全仓保证金：自动补充保证金，余额耗尽才爆仓
-- 爆仓价 = 开仓价 ∓ 总资金 / 数量（总资金含余额）
-- ============================================================

local W, H = 1600, 980

local C = {
    bg      = {0.07, 0.08, 0.10},
    panel   = {0.11, 0.12, 0.15},
    panel2  = {0.13, 0.14, 0.18},
    border  = {0.24, 0.26, 0.32},
    text    = {0.82, 0.84, 0.88},
    dim     = {0.48, 0.50, 0.56},
    accent  = {0.95, 0.72, 0.30},
    up      = {0.40, 0.85, 0.52},
    down    = {0.92, 0.38, 0.40},
    btn     = {0.18, 0.20, 0.26},
    btnHov  = {0.26, 0.29, 0.36},
    btnBuy  = {0.14, 0.26, 0.19},
    btnSell = {0.30, 0.14, 0.16},
    btnWarn = {0.30, 0.26, 0.12},
    grid    = {0.18, 0.19, 0.23},
    cost    = {0.65, 0.55, 0.98},
    warn    = { 0.98, 0.62, 0.20 },
    ma      = {1.00, 0.85, 0.20},
}

local LY = {
    hudH    = 56,
    top     = 68,
    mainH   = 760,
    tradeX  = 16,  tradeW = 500,
    klineX  = 532, klineW = 1052,
    logY    = 844, logH   = 90,
}

local fonts = {}
local canvas
local scale, offX, offY = 1, 0, 0
local mouseLX, mouseLY = 0, 0

local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end
local function inRect(px, py, x, y, w, h)
    return px >= x and px <= x + w and py >= y and py <= y + h
end
local function col(c, a)
    love.graphics.setColor(c[1], c[2], c[3], a or c[4] or 1)
end

-- ============ 字体 ============
local fontDataCache = nil
local function findFontData()
    if fontDataCache then return fontDataCache end
    local paths = {
        "C:/Windows/Fonts/msyh.ttc", "C:/Windows/Fonts/msyhbd.ttc",
        "C:/Windows/Fonts/simhei.ttf", "C:/Windows/Fonts/simsun.ttc",
        "C:/Windows/Fonts/Deng.ttf",
    }
    for _, p in ipairs(paths) do
        local fh = io.open(p, "rb")
        if fh then
            local data = fh:read("*a"); fh:close()
            if data and #data > 0 then
                local ok, fd = pcall(love.filesystem.newFileData, data, "font.ttf")
                if ok and fd then fontDataCache = fd; return fd end
            end
        end
    end
    return nil
end
local function loadFont(size, lineHeight)
    local fd = findFontData()
    local font
    if fd then
        local ok, f = pcall(love.graphics.newFont, fd, size)
        if ok and f then font = f end
    end
    if not font then font = love.graphics.newFont(size) end
    if lineHeight then font:setLineHeight(lineHeight) end
    return font
end

-- ============ 状态 ============
local S = {
    gold = 10000,
    price = 100,
    prevPrice = 100,
    tick = 0,
    bids = {}, asks = {},
    log = {},
    position = { dir = nil, size = 0, entry = 0, leverage = 1, margin = 0 },
    orderQty = "10",
    orderPrice = "",
    priceMode = "market",
    leverage = 5,
    activeInput = nil,
    pending = nil,
    draggingSlider = false,
    sliderRect = nil,
    candles = {},
    cur = { o = 100, h = 100, l = 100, c = 100 },
    tickInCandle = 0,
    marginCalls = 0,   -- 累计追保次数，用于 UI 闪烁提示
}

local KLINE_TICKS = 60

local function addLog(msg)
    table.insert(S.log, 1, string.format("[%05d] %s", S.tick, msg))
    if #S.log > 60 then table.remove(S.log) end
end

local function currentPnl()
    local p = S.position
    if not p.dir then return 0 end
    local dir = p.dir == "long" and 1 or -1
    return (S.price - p.entry) * p.size * dir
end

local function totalFunds()
    return S.gold + S.position.margin
end

-- 爆仓价：开仓价 ∓ 总资金/数量
local function liqPriceFromFunds(dir, entry, size, funds)
    if not dir or size <= 0 then return nil end
    if dir == "long" then
        return entry - funds / size
    else
        return entry + funds / size
    end
end

local function currentLiqPrice()
    local p = S.position
    if not p.dir then return nil end
    return liqPriceFromFunds(p.dir, p.entry, p.size, totalFunds())
end

local function estimateLiqPrice(dir, price, size)
    if size <= 0 then return nil end
    -- 开仓后总资金 = 当前 gold（冻结保证金只是转移）
    return liqPriceFromFunds(dir, price, size, S.gold)
end

local function fmtLiq(v)
    if v == nil then return "—" end
    if v <= 0 then return "安全" end
    return string.format("%.4f", v)
end

local function rebuildBook()
    S.bids, S.asks = {}, {}
    for i = 1, 10 do
        S.bids[i] = { price = S.price - i * 0.1, qty = math.random(50, 600) }
        S.asks[i] = { price = S.price + i * 0.1, qty = math.random(50, 600) }
    end
end

local function fillOrder(po)
    S.position = { dir = po.dir, size = po.size, entry = po.price,
                   leverage = po.leverage, margin = po.margin }
    S.marginCalls = 0
    addLog(string.format("%s成交 %d 股 @ %.2f  %dx",
        po.dir == "long" and "多单" or "空单", po.size, po.price, po.leverage))
end

-- ============ 自动补充保证金 / 爆仓 ============
local function maintainMargin()
    local p = S.position
    if not p.dir then return end
    local pnl = currentPnl()
    -- 保证金必须覆盖浮亏：margin + pnl >= 0
    if p.margin + pnl < 0 then
        local need = -pnl - p.margin + 0.001
        if S.gold >= need then
            S.gold = S.gold - need
            p.margin = p.margin + need
            S.marginCalls = S.marginCalls + 1
        else
            -- 余额不足，全部转入后仍不足 → 爆仓
            p.margin = p.margin + S.gold
            S.gold = 0
            addLog(string.format("⚠ 爆仓！余额耗尽，%s %d 股 强平 @ %.2f",
                p.dir == "long" and "多" or "空", p.size, S.price))
            S.position = { dir = nil, size = 0, entry = 0, leverage = 1, margin = 0 }
            S.marginCalls = 0
        end
    end
end

local function simTick()
    S.tick = S.tick + 1
    S.prevPrice = S.price
    local drift = (math.random() - 0.5) * 0.9
    S.price = math.max(0.01, S.price + drift)
    rebuildBook()

    if S.pending then
        local po = S.pending
        local hit = (po.dir == "long"  and S.price <= po.price)
                 or (po.dir == "short" and S.price >= po.price)
        if hit then
            local po2 = S.pending
            S.pending = nil
            fillOrder(po2)
        end
    end

    local c = S.cur
    c.c = S.price
    if S.price > c.h then c.h = S.price end
    if S.price < c.l then c.l = S.price end
    S.tickInCandle = S.tickInCandle + 1
    if S.tickInCandle >= KLINE_TICKS then
        table.insert(S.candles, c)
        if #S.candles > 100 then table.remove(S.candles, 1) end
        S.cur = { o = S.price, h = S.price, l = S.price, c = S.price }
        S.tickInCandle = 0
    end

    maintainMargin()
end

-- ============ 下单 ============
local function placeOrder(dir)
    if S.position.dir then addLog("已有持仓，请先平仓。") return end
    if S.pending then addLog("已有挂单，请先取消。") return end
    local qty = tonumber(S.orderQty) or 0
    if qty <= 0 then addLog("数量无效。") return end

    local lev = S.leverage
    local price
    if S.priceMode == "market" then
        price = S.price
    else
        price = tonumber(S.orderPrice)
        if not price or price <= 0 then addLog("限价无效。") return end
    end

    local margin = price * qty / lev
    if S.gold < margin then
        addLog(string.format("初始保证金不足（需 %.2f）", margin))
        return
    end
    S.gold = S.gold - margin

    if S.priceMode == "market" then
        fillOrder({ dir = dir, size = qty, price = price, leverage = lev, margin = margin })
    else
        S.pending = { dir = dir, size = qty, price = price, leverage = lev, margin = margin }
        addLog(string.format("%s挂单 %d 股 @ %.2f  %dx  保证金 %.2f",
            dir == "long" and "多单" or "空单", qty, price, lev, margin))
    end
end

local function cancelPending()
    if not S.pending then return end
    S.gold = S.gold + S.pending.margin
    addLog("挂单已取消，保证金返还。")
    S.pending = nil
end

local function closePosition()
    local p = S.position
    if not p.dir then addLog("当前无持仓。") return end
    local pnl = currentPnl()
    local refund = p.margin + pnl
    if refund < 0 then refund = 0 end
    S.gold = S.gold + refund
    addLog(string.format("平仓 %s 盈亏 %+.2f  返还 %.2f",
        p.dir == "long" and "多" or "空", pnl, refund))
    S.position = { dir = nil, size = 0, entry = 0, leverage = 1, margin = 0 }
    S.marginCalls = 0
end

-- ============ UI 原语 ============
local hit = {}
local inputQtyRect, inputPriceRect
local function addHit(x, y, w, h, fn)
    table.insert(hit, { x = x, y = y, w = w, h = h, fn = fn })
end

local function panel(x, y, w, h, title)
    col(C.panel)
    love.graphics.rectangle("fill", x, y, w, h, 4, 4)
    col(C.border)
    love.graphics.rectangle("line", x, y, w, h, 4, 4)
    if title then
        col(C.accent)
        love.graphics.setFont(fonts.title)
        love.graphics.print(title, x + 16, y + 12)
    end
end

local function button(x, y, w, h, label, fn, bg)
    local hov = inRect(mouseLX, mouseLY, x, y, w, h)
    col(hov and C.btnHov or (bg or C.btn))
    love.graphics.rectangle("fill", x, y, w, h, 4, 4)
    col(C.border)
    love.graphics.rectangle("line", x, y, w, h, 4, 4)
    col(C.text)
    love.graphics.setFont(fonts.ui)
    local tw = fonts.ui:getWidth(label)
    love.graphics.print(label, x + (w - tw) / 2, y + (h - fonts.ui:getHeight()) / 2)
    addHit(x, y, w, h, fn)
end

local function inputBox(x, y, w, h, text, active, placeholder)
    col(C.panel2)
    love.graphics.rectangle("fill", x, y, w, h, 3, 3)
    col(active and C.accent or C.border)
    love.graphics.rectangle("line", x, y, w, h, 3, 3)
    if text == "" and placeholder then
        col(C.dim)
        love.graphics.print(placeholder, x + 10, y + (h - fonts.ui:getHeight()) / 2)
    else
        col(C.text)
        love.graphics.print(text, x + 10, y + (h - fonts.ui:getHeight()) / 2)
    end
    if active and (love.timer.getTime() % 1 < 0.5) then
        local tw = fonts.ui:getWidth(text)
        col(C.accent)
        love.graphics.rectangle("fill", x + 10 + tw + 2, y + 7, 1, h - 14)
    end
end

-- ============ 初始化 ============
function love.load()
    math.randomseed(os.time())
    local dw, dh = love.window.getDesktopDimensions()
    local winW = math.min(W, dw - 120)
    local winH = math.min(H, dh - 160)
    love.window.setMode(winW, winH, {
        resizable = true, minwidth = 900, minheight = 550, vsync = 1,
    })
    love.window.setTitle("模拟交易所 v3.3")

    canvas = love.graphics.newCanvas(W, H)
    canvas:setFilter("linear", "linear")

    fonts.ui    = loadFont(14, 1.0)
    fonts.body  = loadFont(15, 1.75)
    fonts.title = loadFont(17, 1.2)
    fonts.big   = loadFont(32, 1.0)
    fonts.small = loadFont(12, 1.4)

    S.price = 100; S.prevPrice = 100
    for i = 1, 40 do
        local o = S.price
        local c = o + (math.random() - 0.5) * 2
        local h = math.max(o, c) + math.random() * 0.6
        local l = math.min(o, c) - math.random() * 0.6
        table.insert(S.candles, { o = o, h = h, l = l, c = c })
        S.price = c
    end
    S.cur = { o = S.price, h = S.price, l = S.price, c = S.price }
    rebuildBook()
    addLog("交易所开盘。")
end

-- ============ 更新 ============
local acc = 0
function love.update(dt)
    dt = math.min(dt, 0.25)
    acc = acc + dt
    while acc >= 0.1 do
        acc = acc - 0.1
        simTick()
    end
end

-- ============ HUD ============
local function drawHUD()
    col(C.panel)
    love.graphics.rectangle("fill", 0, 0, W, LY.hudH)
    col(C.border)
    love.graphics.line(0, LY.hudH, W, LY.hudH)

    col(C.accent)
    love.graphics.setFont(fonts.title)
    love.graphics.print("模拟交易所", 18, 16)

    local pnl = currentPnl()
    love.graphics.setFont(fonts.ui)
    local items = {
        { "余额", string.format("%.2f", S.gold), C.text },
        { "权益", string.format("%.2f", totalFunds() + pnl), C.text },
        { "最新价", string.format("%.2f", S.price), S.price >= S.prevPrice and C.up or C.down },
        { "浮盈", string.format("%+.2f", pnl), pnl >= 0 and C.up or C.down },
        { "持仓", S.position.dir and (S.position.dir == "long" and "多 " or "空 ") .. S.position.size .. " 股" or "—", C.text },
        { "Tick", tostring(S.tick), C.dim },
    }
    local x = 340
    for _, it in ipairs(items) do
        col(C.dim); love.graphics.print(it[1], x, 21)
        col(it[3]); love.graphics.print(it[2], x + 46, 21)
        x = x + 190
    end
end

-- ============ 交易台 ============
local function drawTrade()
    local x, y, w, h = LY.tradeX, LY.top, LY.tradeW, LY.mainH
    panel(x, y, w, h, "交易台")
    local bx, bw = x + 18, w - 36

    local up = S.price >= S.prevPrice
    love.graphics.setFont(fonts.big)
    col(up and C.up or C.down)
    love.graphics.print(string.format("%.2f", S.price), bx, y + 38)

    love.graphics.setFont(fonts.small)
    col(C.dim)
    love.graphics.print(up and "▲ 上行" or "▼ 下行", bx + 170, y + 58)

    love.graphics.printf("余额 " .. string.format("%.2f", S.gold), bx, y + 42, bw, "right")
    love.graphics.printf("权益 " .. string.format("%.2f", totalFunds() + currentPnl()), bx, y + 60, bw, "right")

    col(C.border); love.graphics.line(bx, y + 92, bx + bw, y + 92)

    -- 杠杆滑块
    local ly = y + 108
    love.graphics.setFont(fonts.ui)
    col(C.dim); love.graphics.print("杠杆", bx, ly)
    col(C.accent); love.graphics.print(S.leverage .. "x", bx + 52, ly)
    col(C.dim); love.graphics.setFont(fonts.small)
    love.graphics.printf("1x — 1000x（仅决定初始保证金）", bx, ly + 2, bw, "right")
    love.graphics.setFont(fonts.ui)

    local sx, sy, sw, sh = bx, ly + 34, bw, 6
    S.sliderRect = { x = sx, y = sy - 12, w = sw, h = sh + 24 }
    col(C.border)
    love.graphics.rectangle("fill", sx, sy, sw, sh, 3, 3)
    local t = math.log(S.leverage) / math.log(1000)
    col(C.accent)
    love.graphics.rectangle("fill", sx, sy, sw * t, sh, 3, 3)
    for _, lv in ipairs({ 1, 5, 10, 20, 50, 100, 200, 500, 1000 }) do
        local tt = math.log(lv) / math.log(1000)
        col(C.dim)
        love.graphics.rectangle("fill", sx + sw * tt - 0.5, sy + sh + 2, 1, 4)
    end
    col(S.draggingSlider and C.accent or C.text)
    love.graphics.circle("fill", sx + sw * t, sy + sh / 2, 7)

    -- 数量输入
    local qy = y + 186
    love.graphics.setFont(fonts.ui)
    col(C.dim); love.graphics.print("数量", bx, qy + 9)
    inputQtyRect = { x = bx + 56, y = qy, w = 150, h = 36 }
    inputBox(inputQtyRect.x, inputQtyRect.y, inputQtyRect.w, inputQtyRect.h,
        S.orderQty, S.activeInput == "qty", nil)
    col(C.dim); love.graphics.print("股", bx + 56 + 150 + 10, qy + 9)

    -- 价格模式
    local my = y + 252
    love.graphics.setFont(fonts.ui)
    col(C.dim); love.graphics.print("价格", bx, my + 8)
    button(bx + 56, my, 90, 32, "市价",
        function() S.priceMode = "market"; S.activeInput = nil end,
        S.priceMode == "market" and C.accent or C.btn)
    button(bx + 156, my, 90, 32, "限价",
        function() S.priceMode = "limit" end,
        S.priceMode == "limit" and C.accent or C.btn)

    if S.priceMode == "limit" then
        inputPriceRect = { x = bx + 56, y = my + 42, w = 150, h = 32 }
        inputBox(inputPriceRect.x, inputPriceRect.y, inputPriceRect.w, inputPriceRect.h,
            S.orderPrice, S.activeInput == "price", string.format("%.2f", S.price))
        col(C.dim); love.graphics.setFont(fonts.small)
        love.graphics.print("触发价", bx + 56 + 150 + 10, my + 42 + 9)
        love.graphics.setFont(fonts.ui)
    else
        inputPriceRect = nil
    end

    -- 下单前预估
    local qty = tonumber(S.orderQty) or 0
    local estPrice = S.price
    if S.priceMode == "limit" then
        estPrice = tonumber(S.orderPrice) or S.price
    end
    local estMargin = (qty > 0) and (estPrice * qty / S.leverage) or 0
    local longLiq  = estimateLiqPrice("long",  estPrice, qty)
    local shortLiq = estimateLiqPrice("short", estPrice, qty)

    local ey = y + 344
    love.graphics.setFont(fonts.ui)
    col(C.dim); love.graphics.print("初始保证金", bx, ey)
    col(estMargin > S.gold and C.down or C.text)
    love.graphics.print(string.format("%.2f", estMargin), bx + 100, ey)

    ey = ey + 24
    col(C.dim); love.graphics.print("多单爆仓", bx, ey)
    col(C.down); love.graphics.print(fmtLiq(longLiq), bx + 80, ey)
    col(C.dim); love.graphics.print("空单爆仓", bx + 230, ey)
    col(C.up); love.graphics.print(fmtLiq(shortLiq), bx + 310, ey)

    -- 下单按钮
    local by = y + 404
    button(bx, by, 140, 48, "做多", function() placeOrder("long") end, C.btnBuy)
    button(bx + 152, by, 140, 48, "做空", function() placeOrder("short") end, C.btnSell)
    button(bx + 304, by, 140, 48, "平仓", function() closePosition() end, C.btnWarn)

    -- 挂单
    if S.pending then
        local po = S.pending
        local oy = y + 478
        col(C.panel2)
        love.graphics.rectangle("fill", bx, oy, bw, 70, 4, 4)
        col(C.border)
        love.graphics.rectangle("line", bx, oy, bw, 70, 4, 4)
        love.graphics.setFont(fonts.ui)
        col(C.dim); love.graphics.print("挂单", bx + 12, oy + 10)
        col(po.dir == "long" and C.up or C.down)
        love.graphics.print(string.format("%s %d 股 @ %.2f  %dx",
            po.dir == "long" and "多" or "空", po.size, po.price, po.leverage), bx + 60, oy + 10)
        button(bx + bw - 110, oy + 34, 96, 28, "取消挂单", cancelPending, C.btnWarn)
        col(C.dim); love.graphics.setFont(fonts.small)
        love.graphics.print(string.format("保证金 %.2f 已冻结", po.margin), bx + 12, oy + 44)
    end

    -- 追保提示
    if S.marginCalls > 0 and S.position.dir then
        col(C.warn)
        love.graphics.setFont(fonts.small)
        love.graphics.print(string.format("⚡ 已自动追保 %d 次（保证金 %.2f）",
            S.marginCalls, S.position.margin), bx, y + h - 54)
    end

    col(C.dim)
    love.graphics.setFont(fonts.small)
    love.graphics.print("浮亏侵蚀保证金时自动从余额补充，余额耗尽才爆仓", bx, y + h - 32)
end

-- ============ K线 + 十档 + 持仓详情 ============
local function drawKline()
    local x, y, w, h = LY.klineX, LY.top, LY.klineW, LY.mainH
    panel(x, y, w, h, "K线 · 十档对弈")

    local kx, ky, kw, kh = x + 18, y + 52, 600, 480
    local dx = kx + kw + 48 + 10
    local dw = x + w - 18 - dx

    local list = {}
    for _, c in ipairs(S.candles) do table.insert(list, c) end
    table.insert(list, S.cur)
    local start = math.max(1, #list - 60 + 1)
    local show = {}
    for i = start, #list do table.insert(show, list[i]) end

    -- 计算 MA5（基于完整 list，避免可见区左侧丢数据）
    local MA_PERIOD = 5
    local maValues = {}
    for i = MA_PERIOD, #list do
        local sum = 0
        for j = i - MA_PERIOD + 1, i do
            sum = sum + list[j].c
        end
        maValues[i] = sum / MA_PERIOD
    end

    -- 价格范围（蜡烛 + 成本 + 均线）
    local minP, maxP = math.huge, -math.huge
    for _, c in ipairs(show) do
        minP = math.min(minP, c.l); maxP = math.max(maxP, c.h)
    end
    if S.position.dir then
        minP = math.min(minP, S.position.entry)
        maxP = math.max(maxP, S.position.entry)
    end
    for i = start, #list do
        if maValues[i] then
            minP = math.min(minP, maValues[i])
            maxP = math.max(maxP, maValues[i])
        end
    end
    if minP == maxP then minP = minP - 1; maxP = maxP + 1 end
    local pad = (maxP - minP) * 0.12
    minP = minP - pad; maxP = maxP + pad

    local function py(p) return ky + kh * (1 - (p - minP) / (maxP - minP)) end

    -- 网格与价格标签
    love.graphics.setFont(fonts.small)
    for i = 0, 4 do
        local p = minP + (maxP - minP) * i / 4
        local yy = py(p)
        col(C.grid); love.graphics.line(kx, yy, kx + kw, yy)
        col(C.dim); love.graphics.print(string.format("%.2f", p), kx + kw + 6, yy - 7)
    end

    -- 蜡烛
    local cw = kw / #show
    for i, c in ipairs(show) do
        local cx = kx + (i - 1) * cw + cw / 2
        col(c.c >= c.o and C.up or C.down)
        love.graphics.line(cx, py(c.h), cx, py(c.l))
        local top = math.min(py(c.o), py(c.c))
        local bot = math.max(py(c.o), py(c.c))
        local bodyW = math.max(1, cw * 0.62)
        love.graphics.rectangle("fill", cx - bodyW / 2, top, bodyW, math.max(1, bot - top))
    end

    -- MA5 黄色均线
    col(C.ma)
    love.graphics.setLineWidth(1.5)
    local prevX, prevY = nil, nil
    for i = 1, #show do
        local idx = start + i - 1
        local ma = maValues[idx]
        if ma then
            local cx = kx + (i - 1) * cw + cw / 2
            local cy = py(ma)
            if prevX then
                love.graphics.line(prevX, prevY, cx, cy)
            end
            prevX, prevY = cx, cy
        end
    end
    love.graphics.setLineWidth(1)

    -- 成本线
    if S.position.dir then
        local ep = S.position.entry
        local ey = py(ep)
        if ey >= ky and ey <= ky + kh then
            col(C.cost)
            love.graphics.line(kx, ey, kx + kw, ey)
            love.graphics.setFont(fonts.small)
            love.graphics.print(string.format("成本 %.2f", ep), kx + 4, ey - 14)
        end
    end

    -- 爆仓线
    local liq = currentLiqPrice()
    if liq and liq > 0 then
        local lyy = py(liq)
        if lyy >= ky and lyy <= ky + kh then
            col(C.down, 0.7)
            for i = 0, kw, 10 do
                love.graphics.line(kx + i, lyy, kx + math.min(i + 5, kw), lyy)
            end
            love.graphics.setFont(fonts.small)
            love.graphics.print(string.format("爆仓 %.4f", liq), kx + 4, lyy - 14)
        end
    end

    -- 当前价线
    col(C.accent)
    love.graphics.line(kx, py(S.price), kx + kw, py(S.price))

    -- 图例
    col(C.ma)
    love.graphics.print("MA5", kx + kw - 36, ky + 4)

    -- 十档对弈
    local rowH = kh / 21
    local yy = ky
    local maxQty = 1
    for i = 1, 10 do
        maxQty = math.max(maxQty, S.asks[i].qty, S.bids[i].qty)
    end
    local th = (rowH - fonts.small:getHeight()) / 2

    for i = 10, 1, -1 do
        local a = S.asks[i]
        local bw2 = dw * a.qty / maxQty
        col(C.down, 0.14)
        love.graphics.rectangle("fill", dx + dw - bw2, yy, bw2, rowH - 1)
        col(C.down)
        love.graphics.print("卖" .. i, dx + 2, yy + th)
        love.graphics.printf(string.format("%.2f", a.price), dx, yy + th, dw, "center")
        col(C.dim)
        love.graphics.printf(tostring(a.qty), dx, yy + th, dw - 2, "right")
        yy = yy + rowH
    end
    col(C.panel2)
    love.graphics.rectangle("fill", dx, yy, dw, rowH)
    col(S.price >= S.prevPrice and C.up or C.down)
    love.graphics.print("最新", dx + 2, yy + th)
    love.graphics.printf(string.format("%.2f", S.price), dx, yy + th, dw, "center")
    yy = yy + rowH
    for i = 1, 10 do
        local b = S.bids[i]
        local bw2 = dw * b.qty / maxQty
        col(C.up, 0.14)
        love.graphics.rectangle("fill", dx + dw - bw2, yy, bw2, rowH - 1)
        col(C.up)
        love.graphics.print("买" .. i, dx + 2, yy + th)
        love.graphics.printf(string.format("%.2f", b.price), dx, yy + th, dw, "center")
        col(C.dim)
        love.graphics.printf(tostring(b.qty), dx, yy + th, dw - 2, "right")
        yy = yy + rowH
    end

    col(C.border)
    love.graphics.line(x + 18, y + 548, x + w - 18, y + 548)

    -- 持仓详情
    local p = S.position
    local pnl = currentPnl()
    local pnlPct = p.dir and (pnl / p.margin * 100) or 0
    local dy = y + 558
    love.graphics.setFont(fonts.ui)
    local rows = {
        { "持仓方向", p.dir and (p.dir == "long" and "做多" or "做空") or "空仓",
          p.dir and (p.dir == "long" and C.up or C.down) or C.dim },
        { "持仓数量", p.dir and (p.size .. " 股") or "—", C.text },
        { "开仓均价", p.dir and string.format("%.2f", p.entry) or "—", C.text },
        { "杠杆", p.dir and (p.leverage .. "x") or "—", C.text },
        { "保证金", p.dir and string.format("%.2f", p.margin) or "—", C.text },
        { "爆仓价", p.dir and fmtLiq(currentLiqPrice()) or "—", C.down },
        { "浮盈浮亏", p.dir and string.format("%+.2f", pnl) or "—", pnl >= 0 and C.up or C.down },
        { "收益率", p.dir and string.format("%+.1f%%", pnlPct) or "—",
          pnl >= 0 and C.up or C.down },
    }
    local ry = dy
    for _, r in ipairs(rows) do
        col(C.dim); love.graphics.print(r[1], x + 22, ry)
        col(r[3]); love.graphics.printf(r[2], x + 22, ry, w - 44, "right")
        ry = ry + 24
    end
end

-- ============ 日志 ============
local function drawLog()
    local x, y, w, h = 16, LY.logY, W - 32, LY.logH
    panel(x, y, w, h)
    love.graphics.setFont(fonts.small)
    local ly = y + 12
    for i = 1, math.min(3, #S.log) do
        col(i == 1 and C.text or C.dim)
        love.graphics.print(S.log[i], x + 16, ly)
        ly = ly + 22
    end
end

-- ============ 绘制 ============
local function updateScale()
    local ww, wh = love.graphics.getDimensions()
    scale = math.min(ww / W, wh / H)
    offX = (ww - W * scale) / 2
    offY = (wh - H * scale) / 2
end

function love.draw()
    hit = {}
    inputQtyRect, inputPriceRect = nil, nil
    updateScale()

    local mx, my = love.mouse.getPosition()
    mouseLX = (mx - offX) / scale
    mouseLY = (my - offY) / scale

    love.graphics.setCanvas(canvas)
    love.graphics.clear(C.bg)

    drawHUD()
    drawTrade()
    drawKline()
    drawLog()

    col(C.dim)
    love.graphics.setFont(fonts.small)
    love.graphics.print("拖动杠杆滑块 · 点击输入框输入 · Esc 退出", 18, H - 22)

    love.graphics.setCanvas()
    love.graphics.clear(0, 0, 0)
    love.graphics.setColor(1, 1, 1)
    love.graphics.draw(canvas, offX, offY, 0, scale, scale)
end

-- ============ 输入 ============
function love.mousepressed(mx, my, b)
    if b ~= 1 then return end
    local lx = (mx - offX) / scale
    local ly = (my - offY) / scale

    if S.sliderRect and inRect(lx, ly, S.sliderRect.x, S.sliderRect.y, S.sliderRect.w, S.sliderRect.h) then
        S.draggingSlider = true
        local t = clamp((lx - S.sliderRect.x) / S.sliderRect.w, 0, 1)
        S.leverage = clamp(math.floor(1000 ^ t + 0.5), 1, 1000)
        return
    end

    if inputQtyRect and inRect(lx, ly, inputQtyRect.x, inputQtyRect.y, inputQtyRect.w, inputQtyRect.h) then
        S.activeInput = "qty"; return
    end
    if inputPriceRect and inRect(lx, ly, inputPriceRect.x, inputPriceRect.y, inputPriceRect.w, inputPriceRect.h) then
        S.activeInput = "price"; return
    end
    S.activeInput = nil

    for i = #hit, 1, -1 do
        local r = hit[i]
        if inRect(lx, ly, r.x, r.y, r.w, r.h) then r.fn(); return end
    end
end

function love.mousemoved(mx, my, dx, dy)
    if S.draggingSlider and S.sliderRect then
        local lx = (mx - offX) / scale
        local t = clamp((lx - S.sliderRect.x) / S.sliderRect.w, 0, 1)
        S.leverage = clamp(math.floor(1000 ^ t + 0.5), 1, 1000)
    end
end

function love.mousereleased(mx, my, b)
    if b == 1 then S.draggingSlider = false end
end

function love.textinput(t)
    if S.activeInput == "qty" then
        if t:match("^%d$") and #S.orderQty < 8 then
            if S.orderQty == "0" then S.orderQty = t else S.orderQty = S.orderQty .. t end
        end
    elseif S.activeInput == "price" then
        if (t:match("^%d$") or t == ".") and #S.orderPrice < 10 then
            if t == "." and S.orderPrice:find("%.") then return end
            S.orderPrice = S.orderPrice .. t
        end
    end
end

function love.keypressed(key)
    if S.activeInput then
        if key == "backspace" then
            if S.activeInput == "qty" then
                S.orderQty = S.orderQty:sub(1, -2)
                if S.orderQty == "" then S.orderQty = "0" end
            else
                S.orderPrice = S.orderPrice:sub(1, -2)
            end
        elseif key == "return" or key == "kpenter" or key == "escape" then
            S.activeInput = nil
        end
        return
    end
    if key == "escape" then love.event.quit() end
end
