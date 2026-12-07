-- AIPlayer / World/Dice.lua
-- 纯数学。骰子概率不交给 LLM 猜,LLM 只负责"这 62% 值不值得赌"。

local D = {}

-- P(d20 + mod >= dc),adv/dis 为标准 5e 双骰取高/取低
-- 返回值 0..1
function D.pCheck(dc, mod, mode)
    local need = dc - (mod or 0)
    if need <= 1 then return 1.0 end
    if need > 20 then
        -- 只有大成功规则下才有 5%,普通检定直接 0
        if mode == "crit_success" then return 0.05 end
        return 0.0
    end
    if mode == "adv" then
        -- P(max>=need) = 1 - ((need-1)/20)^2
        local p = 1 - ((need - 1) / 20) ^ 2
        return p
    elseif mode == "dis" then
        -- P(min>=need) = ((21-need)/20)^2
        return ((21 - need) / 20) ^ 2
    end
    return (21 - need) / 20
end

-- 攻击命中率:自然 1 必失、自然 20 必中
function D.pHit(targetAc, attackBonus, mode)
    local base = D.pCheck(targetAc, attackBonus, mode)
    if mode ~= "dis" then base = base + 0.05 end -- 大成功
    base = base - 0.05                     -- 大失败
    if base < 0 then base = 0 end
    if base > 1 then base = 1 end
    return base
end

-- 豁免成功率(对抗固定 DC)
function D.pSave(dc, saveBonus, mode)
    return D.pCheck(dc, saveBonus, mode)
end

-- 期望伤害:命中率 * 期望骰 + 暴击额外
function D.expectedDamage(diceAvg, bonus, pHit, critChance)
    critChance = critChance or 0.05
    return pHit * (diceAvg + (bonus or 0)) + critChance * diceAvg * 0.5
end

-- 给定一组选项的成功率,返回排序后的索引(高→低)
function D.rank(options)
    local idx = {}
    for i = 1, #options do idx[i] = i end
    table.sort(idx, function(a, b)
        local pa = options[a].p or 0
        local pb = options[b].p or 0
        if pa == pb then return a < b end
        return pa > pb
    end)
    return idx
end

-- 战斗粗估:只用可读到的 HP / AC / 人数 / 等级。
-- 这不是模拟器,是"要不要现在就打"的启发式,置信度固定 low。
function D.combatEstimate(party, enemies, rng)
    local function sideScore(units, isEnemy)
        local hp, acSum, n = 0, 0, 0
        for _, u in ipairs(units or {}) do
            if not u.downed then
                hp = hp + (u.hp or 0)
                acSum = acSum + (u.ac or 10)
                n = n + 1
            end
        end
        if n == 0 then return 0 end
        local ac = acSum / n
        -- 有效血量:护甲每高于 10 一点,等价于多活 5%
        local eff = hp * (1 + math.max(0, ac - 10) * 0.05)
        -- 人数优势:每多一个人多 12% 输出权重
        eff = eff * (1 + (n - 1) * 0.12)
        if isEnemy then eff = eff * 1.05 end -- 敌人默认有主场/数量修正
        return eff
    end

    local a = sideScore(party, false)
    local b = sideScore(enemies, true)
    if a <= 0 then return { winProb = 0, verdict = "lose", confidence = "low" } end
    if b <= 0 then return { winProb = 1, verdict = "win", confidence = "high" } end

    local ratio = a / b
    -- 用 logistic 把比值压到 0..1
    local winProb = 1 / (1 + math.exp(-2.2 * math.log(ratio)))
    local verdict = "even"
    if winProb >= 0.72 then verdict = "win"
    elseif winProb <= 0.33 then verdict = "lose" end

    return {
        winProb = winProb,
        verdict = verdict,
        confidence = "low",
        partyScore = a,
        enemyScore = b,
        ratio = ratio,
        note = "启发式估算,未计入技能/地形/先手;仅用于决定是否先手偷袭或绕路",
    }
end

return D
