local StateMachine = require(script.Parent.Parent.Libs.StateMachine)
local CollectionService = game:GetService("CollectionService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Network = require(ReplicatedStorage:WaitForChild("Network"))
local Players = game:GetService("Players")
local PlayerService = require(script.Parent.Parent.Player.PlayerService)
local TeamManager = require(script.Parent.Parent.Team.TeamManager)
local BallConfig = require(script.Parent.BallConfig)

local function debugPrint(...)
	if BallConfig.DEBUG then
		print("[ballManager]", ...)
	end
end
local ballManager = {}
ballManager.__index = ballManager

local FLIGHT_HEIGHT = BallConfig.FLIGHT_HEIGHT
local PICKUP_RANGE = BallConfig.PICKUP_RANGE
local THROW_SPEED = BallConfig.THROW_SPEED
local FLOOR_Y = BallConfig.FLOOR_Y
local SPAWN_MARGIN = BallConfig.SPAWN_MARGIN
local BOUNDS_TAG = BallConfig.BOUNDS_TAG
local CENTER_TAG = BallConfig.CENTER_TAG

local allManagers = {}

-- Para ler holder sem precisar sincronizar tabela

function ballManager.GetHeldBy(player)
	for _, manager in allManagers do
		if manager.Holder == player then
			return manager
		end
	end
	return nil
end

local function isAlive(player: Player?): boolean
	local character = player and player.Character
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	return humanoid ~= nil and humanoid.Health > 0
end

local tagCache = {}
local function getTagged(tag)
	local cached = tagCache[tag]
	if cached and cached.Parent then
		return cached
	end

	local part = CollectionService:GetTagged(tag)[1]
	if part and part:IsA("BasePart") then
		tagCache[tag] = part
		return part
	end
	return nil
end

function ballManager.new(ball)
	local self = setmetatable({}, ballManager)

	self.ball = ball

	-- Melhor só aproveitar o proximityprompt do que criar um sistema apenas para personalizar.

	local prompt = ball.ProximityPrompt
	prompt.Style = Enum.ProximityPromptStyle.Custom
	prompt.MaxActivationDistance = PICKUP_RANGE
	prompt.RequiresLineOfSight = false

	self.FSM = StateMachine.new()
	self.FSM:DefineStates({
		{
			Name = "Free",
			From = { "Flying", "Falling", "Rolling" },
			Started = function()
				self.ball.Anchored = true
				self.ball.ProximityPrompt.Enabled = true
			end,
			Exited = function()
				self.ball.ProximityPrompt.Enabled = false
			end,
		},
		{
			Name = "Held",
			From = { "Free", "Flying", "Rolling", "Falling" },
			Started = function()
				self.Roll = nil
				self.Fall = nil

				self.ball.CanCollide = false
				self.ball.CanTouch = false
				self.ball.CanQuery = false
				self.ball.Massless = true
			end,

			Exited = function()
				-- o weld já foi destruído por ThrowSuccess / Release
				for property, value in self.DefaultPhysics do
					self.ball[property] = value
				end
			end,
		},
		{
			Name = "Flying",
			From = { "Held" },
			Started = function()
				self:SetFlightFilter(self.Thrower and self.Thrower.Character)
			end,
			Exited = function()
				self:SetFlightFilter()
			end,
			Update = function(dt)
				self:UpdateFlight(dt)
			end,
		},
		{
			Name = "Falling",
			From = { "Flying", "Held" },
			Update = function(dt)
				self:UpdateFalling(dt)
			end,
			Exited = function()
				self.ball.ProximityPrompt.Enabled = false
			end,
		},
		{
			Name = "Rolling",
			From = { "Falling" },
			Started = function()
				self.ball.ProximityPrompt.Enabled = true
			end,
			Update = function(dt)
				self:UpdateRolling(dt)
			end,
			Exited = function()
				self.ball.ProximityPrompt.Enabled = false
			end,
		},
	})
	self.Thrower = nil
	self.Holder = nil
	self.weld = nil

	self.Flight = {
		Direction = nil,
		Speed = 0,
		Y = nil,
		Travelled = 0,
	}

	self.Physics = {
		BounceFactor = 0.92,
		WallBounceFactor = 0.85,
	}

	self.FallConfig = {
		Gravity = 45, -- cai devagar
		BounceDamping = 0.90, -- QUICA ALTO (antes 0.82)
		GroundFriction = 0.965, -- desliza bastante
		AirResistance = 0.89,
	}

	ball.CanCollide = false

	self.DefaultPhysics = {
		CanCollide = ball.CanCollide,
		CanTouch = ball.CanTouch,
		CanQuery = ball.CanQuery,
		Massless = ball.Massless,
	}

	self.Fall = nil
	self.Roll = nil

	self.FlightRaycastParams = RaycastParams.new()
	self.FlightRaycastParams.FilterType = Enum.RaycastFilterType.Exclude
	self.FlightRaycastParams.FilterDescendantsInstances = { ball }

	self.HeightRaycastParams = RaycastParams.new()
	self.HeightRaycastParams.FilterType = Enum.RaycastFilterType.Exclude

	allManagers[ball] = self

	self:ConnectEvents()
	return self
end

function ballManager:ConnectEvents()
	self.ball.ProximityPrompt.Triggered:Connect(function(player)
		local ok, reason = self:Pickup(player)
		if not ok then
			print(player.Name .. " não pegou a bola:", reason, "/ estado:", self.FSM.CurrentState)
		end
	end)
end

function ballManager:CanPickup(player)
	local catchable = self.FSM:Is("Free")
		or self.FSM:Is("Rolling")
		or (self.FSM:Is("Falling") and self.Fall ~= nil and self.Fall.Grounded == true)
	if not catchable then
		return false, "BallNotCatchable"
	end

	if typeof(player) ~= "Instance" or not player:IsA("Player") then
		return false, "InvalidPlayer"
	end

	if not isAlive(player) then
		return false, "Dead"
	end

	if not TeamManager.HasTeam(player) then
		return false, "NoTeam"
	end

	local playerManager = PlayerService:GetPlayerManager(player)
	if not playerManager or not playerManager.FSM:Is("Normal") then
		return false, "NotNormalState"
	end

	if ballManager.GetHeldBy(player) then
		return false, "AlreadyHeld"
	end

	local root = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
	if not root or (root.Position - self.ball.Position).Magnitude > PICKUP_RANGE then
		return false, "TooFar"
	end

	return true
end

function ballManager:Pickup(player)
	local ok, reason = self:CanPickup(player)
	if not ok then
		return false, reason
	end

	if not self:AttachToHolder(player) then
		return false, "AttachFailed"
	end

	debugPrint(player.Name .. " pegou a bola")

	Network.FireBindable("BallPickedUp", player)
	return true
end

function ballManager:AttachToHolder(player)
	if ballManager.GetHeldBy(player) then
		return false -- um jogador nunca segura duas bolas, hahahaha que delicia
	end

	local character = player.Character
	local hand = character and character:FindFirstChild("RightHand")
	if not hand then
		return false
	end

	if not self:SetState("Held") then
		return false
	end

	self:SetHolder(player)
	self.ball.Anchored = false
	self.ball.CFrame = hand.CFrame

	local weld = Instance.new("WeldConstraint")
	weld.Part0 = self.ball
	weld.Part1 = hand
	weld.Parent = self.ball
	self.weld = weld

	return true
end

-- Encerra a posse da bola. A bola cai onde está (não volta para a arena).
-- Seguro de chamar várias vezes: se não estiver em Held, não faz nada.
function ballManager:Release(reason)
	if not self.FSM:Is("Held") then
		return false
	end

	-- Guarda a posição antes de soltar, para a bola não cair pela física do Roblox
	local position = self.ball.Position

	if self.weld then
		self.weld:Destroy()
		self.weld = nil
	end

	self.ball.Anchored = true
	self.ball.Position = position
	self.Holder = nil
	self.FlightRaycastParams.FilterDescendantsInstances = { self.ball }

	print("[ballManager] Release:", reason)

	-- Cai e rola pelo fluxo normal (Falling -> Rolling -> Free)
	self:StartFalling(Vector3.zero)
	return true
end

function ballManager:PickupSuccess(player)
	if not self:AttachToHolder(player) then
		return false
	end

	debugPrint("O jogador " .. player.Name .. " pegou a bola")

	Network.FireBindable("BallPickedUp", player)
	return true
end

function ballManager:ParryCatch(player)
	if not self.FSM:Is("Flying") then
		return false
	end

	local thrower = self.Thrower

	-- Anexa ANTES de limpar o voo: se falhar, a bola continua voando normalmente.
	if not self:AttachToHolder(player) then
		return false
	end

	self:ClearFlight()
	self.FlightRaycastParams.FilterDescendantsInstances = { self.ball }
	self.Thrower = nil

	Network.FireBindable("BallParried", { Catcher = player, Thrower = thrower })
	return true
end

function ballManager:CanThrow(player)
	return self.Holder == player and self.FSM:Is("Held")
end

function ballManager:ThrowRequest(player, target)
	if not self:CanThrow(player) then
		return false, "CannotThrow"
	end

	local direction = target - self.ball.Position
	direction = Vector3.new(direction.X, 0, direction.Z)

	if direction.Magnitude < 1 then
		return false
	end

	direction = direction.Unit

	local flightY = self:GetFlightHeight(player)
	if not flightY then
		warn("Não foi possível encontrar o chão.")
		return false
	end

	self.Flight.Direction = direction
	self.Flight.Speed = THROW_SPEED
	self.Flight.Y = flightY
	self.Flight.Travelled = 0

	if self.weld then
		self.weld:Destroy()
		self.weld = nil
	end

	self.Thrower = self.Holder
	self.Holder = nil
	self.ball.Anchored = true

	-- A bola nasce soldada à mão do arremessador, sobreposta ao personagem.
	-- Sem excluir o arremessador do raycast de voo, o primeiro Spherecast
	-- acerta o próprio lançador e aborta o voo (Falling/Rolling prematuros),
	-- principalmente com o jogador em movimento.
	local throwerCharacter = player.Character
	if throwerCharacter then
		self.FlightRaycastParams.FilterDescendantsInstances = { self.ball, throwerCharacter }
	else
		self.FlightRaycastParams.FilterDescendantsInstances = { self.ball }
	end

	self.ball.Position = Vector3.new(self.ball.Position.X, flightY, self.ball.Position.Z)

	self:SetState("Flying")

	print("Bola lançada | Velocidade:", THROW_SPEED, "| Altura:", flightY)
	return true
end

function ballManager:GetFlightHeight(player)
	local character = player.Character
	if not character then
		return nil
	end

	self.HeightRaycastParams.FilterDescendantsInstances = {
		self.ball,
		character,
	}

	local origin = self.ball.Position
	local direction = Vector3.new(0, -100, 0)
	local result = workspace:Raycast(origin, direction, self.HeightRaycastParams)

	if not result then
		return nil
	end

	local groundY = result.Position.Y
	local flightY = groundY + FLIGHT_HEIGHT

	local charHRP = character:FindFirstChild("HumanoidRootPart")
	if charHRP then
		flightY = math.max(flightY, charHRP.Position.Y + 1)
	end

	return flightY
end

function ballManager:GetBallRadius()
	return math.min(self.ball.Size.X, self.ball.Size.Y, self.ball.Size.Z) / 2
end

function ballManager:IsInMotion()
	return self.FSM:Is("Flying") or self.FSM:Is("Falling") or self.FSM:Is("Rolling")
end

function ballManager:IsOutOfBounds(position)
	local bounds = getTagged(BOUNDS_TAG)
	if not bounds then
		return false
	end
	local localPos = bounds.CFrame:PointToObjectSpace(position)
	local half = bounds.Size / 2
	return math.abs(localPos.X) > half.X or math.abs(localPos.Y) > half.Y or math.abs(localPos.Z) > half.Z
end

-- Sorteia um ponto X/Z dentro da área da part, respeitando a rotação dela.
-- O Y NÃO vem da part: é sempre o chão fixo + raio da bola.
function ballManager:GetRandomSpawnPosition(area)
	local margin = self:GetBallRadius() + SPAWN_MARGIN
	local halfX = math.max(area.Size.X / 2 - margin, 0)
	local halfZ = math.max(area.Size.Z / 2 - margin, 0)

	local offset = Vector3.new((math.random() * 2 - 1) * halfX, 0, (math.random() * 2 - 1) * halfZ)

	local worldPoint = area.CFrame:PointToWorldSpace(offset)
	return Vector3.new(worldPoint.X, FLOOR_Y + self:GetBallRadius(), worldPoint.Z)
end

function ballManager:ResetToArena(reason)
	if not self:IsInMotion() then
		return false -- bola Held ou já Free nunca é resetada
	end

	local center = getTagged(CENTER_TAG)
	if not center then
		warn("[ballManager] nenhuma peça com a tag " .. CENTER_TAG .. "; reset ignorado")
		return false
	end

	self:ClearFlight()
	self.Fall = nil
	self.Roll = nil

	-- Garante que uma saída de emergência do voo também restaure o filtro.
	self.FlightRaycastParams.FilterDescendantsInstances = { self.ball }

	self.ball.Position = self:GetRandomSpawnPosition(center)

	print("[ballManager] reset:", reason)
	return self:SetState("Free")
end
-- Voo horizontal

function ballManager:UpdateFlight(dt)
	local direction = self.Flight.Direction
	local speed = self.Flight.Speed
	local y = self.Flight.Y

	if not direction then
		return
	end

	local displacement = direction * speed * dt

	self.Flight.Travelled = self.Flight.Travelled + displacement.Magnitude
	if self.Flight.Travelled > BallConfig.MAX_FLIGHT_DISTANCE then
		self:ResetToArena("max_distance")
		return
	end

	if self.Thrower then
		local from = self.ball.Position
		local to = from + displacement
		for _, candidate in Players:GetPlayers() do
			if
				candidate ~= self.Thrower
				and Network.InvokeBindable("ParryCheck", self.Thrower, candidate, from, to)
				and self:ParryCatch(candidate)
			then
				return
			end
		end
	end

	local result =
		workspace:Spherecast(self.ball.Position, self:GetBallRadius(), displacement, self.FlightRaycastParams)

	if result then
		self:OnFlightHit(result)
		return
	end

	local newPosition = self.ball.Position + displacement
	self.ball.Position = Vector3.new(newPosition.X, y, newPosition.Z)
end
--
function ballManager:OnFlightHit(result)
	local hitPart = result.Instance
	local model = hitPart:FindFirstAncestorOfClass("Model")
	local target = model and Players:GetPlayerFromCharacter(model)

	if target and self.Thrower and target ~= self.Thrower then
		if
			Network.InvokeBindable("ParryCheck", self.Thrower, target, self.ball.Position, result.Position)
			and self:ParryCatch(target)
		then
			return -- agarrou: sem dano e sem ricochete
		end

		print("HIT PLAYER:", target.Name, "| arremessador:", self.Thrower.Name)
		Network.FireBindable("BallHit", self.Thrower, target)
	else
		print("Atingiu:", hitPart:GetFullName(), "| Thrower:", self.Thrower)
	end

	local normal = result.Normal
	-- ...resto igual
	local velocity = self.Flight.Direction * self.Flight.Speed

	local reflected = velocity - 2 * velocity:Dot(normal) * normal
	reflected = Vector3.new(reflected.X, 0, reflected.Z)

	reflected *= self.Physics.BounceFactor
	self:ClearFlight()

	-- Se bateu no chão, perde MENOS energia horizontal (antes era 0.5)
	if normal.Y > 0.7 then
		reflected *= 0.75
	end

	self:StartFalling(reflected)
end

function ballManager:ClearFlight()
	self.Flight.Direction = nil
	self.Flight.Speed = 0
	self.Flight.Y = nil
	self.Flight.Travelled = 0
end

function ballManager:SetFlightFilter(extra: Instance?)
	if extra then
		self.FlightRaycastParams.FilterDescendantsInstances = { self.ball, extra }
	else
		self.FlightRaycastParams.FilterDescendantsInstances = { self.ball }
	end
end

function ballManager:StartFalling(horizontalVelocity)
	self.FlightRaycastParams.FilterDescendantsInstances = { self.ball }

	self.Fall = {
		HorizontalVelocity = horizontalVelocity,
		VerticalVelocity = 0,
		Gravity = self.FallConfig.Gravity,
		BounceDamping = self.FallConfig.BounceDamping,
		GroundFriction = self.FallConfig.GroundFriction,
		AirResistance = self.FallConfig.AirResistance,
		Position = self.ball.Position,
		Grounded = false,
	}

	self:SetState("Falling")
end

function ballManager:UpdateFalling(dt)
	local fall = self.Fall
	if not fall then
		return
	end

	-- Gravidade
	fall.VerticalVelocity -= fall.Gravity * dt

	-- Resistência no ar mínima
	fall.HorizontalVelocity *= fall.AirResistance ^ dt

	local velocity = Vector3.new(fall.HorizontalVelocity.X, fall.VerticalVelocity, fall.HorizontalVelocity.Z)

	local displacement = velocity * dt
	local nextPosition = self.ball.Position + displacement

	-- Detecção do chão

	local groundY = self:GetGroundYAtPosition(self.ball.Position)

	if groundY then
		local ballRadius = self:GetBallRadius()
		local nextBallBottomY = nextPosition.Y - ballRadius

		if nextBallBottomY <= groundY then
			-- Posiciona no chão
			self.ball.Position = Vector3.new(nextPosition.X, groundY + ballRadius, nextPosition.Z)
			fall.Position = self.ball.Position

			-- Checagem de toque, pegar liberado ao tocar o chão.

			if not fall.Grounded then
				fall.Grounded = true
				self.ball.ProximityPrompt.Enabled = true
			end

			-- QUICADA: inverte e aplica damping

			fall.VerticalVelocity = math.abs(fall.VerticalVelocity) * fall.BounceDamping
			fall.HorizontalVelocity *= fall.GroundFriction

			debugPrint("QUICOU! VY:", fall.VerticalVelocity, "| HY:", fall.HorizontalVelocity.Magnitude)

			if math.abs(fall.VerticalVelocity) < 3 then
				fall.VerticalVelocity = 0
				self:StartRolling(fall.HorizontalVelocity)
				return
			end

			return
		end
	end

	-- Detectação de parede

	local horizontalDisplacement = Vector3.new(displacement.X, 0, displacement.Z)

	if horizontalDisplacement.Magnitude > 0.01 then
		local result = workspace:Spherecast(
			self.ball.Position,
			self:GetBallRadius(),
			horizontalDisplacement,
			self.FlightRaycastParams
		)

		if result then
			local normal = result.Normal

			if normal.Y <= 0.7 then
				local reflected = fall.HorizontalVelocity - 2 * fall.HorizontalVelocity:Dot(normal) * normal

				reflected = Vector3.new(reflected.X, 0, reflected.Z)
				reflected *= self.Physics.WallBounceFactor

				fall.HorizontalVelocity = reflected

				self.ball.Position = result.Position + normal * (self:GetBallRadius() + 0.05)

				fall.Position = self.ball.Position
				return
			end
		end
	end

	-- Sem colisão
	fall.Position = nextPosition
	self.ball.Position = nextPosition

	if nextPosition.Y < BallConfig.VOID_Y then
		self:ResetToArena("void")
	end
end

-- Rolamento

function ballManager:StartRolling(horizontalVelocity)
	self.Roll = {
		Velocity = horizontalVelocity,
		Friction = 0.16,
		StopThreshold = 5,
	}

	self.Fall = nil
	self:SetState("Rolling")
end

function ballManager:UpdateRolling(dt)
	local roll = self.Roll
	if not roll then
		return
	end

	roll.Velocity *= roll.Friction ^ dt

	local displacement = Vector3.new(roll.Velocity.X * dt, 0, roll.Velocity.Z * dt)

	local result =
		workspace:Spherecast(self.ball.Position, self:GetBallRadius(), displacement, self.FlightRaycastParams)

	if result then
		local normal = result.Normal
		local reflected = roll.Velocity - 2 * roll.Velocity:Dot(normal) * normal
		reflected = Vector3.new(reflected.X, 0, reflected.Z)
		reflected *= self.Physics.WallBounceFactor

		roll.Velocity = reflected
		self.ball.Position = result.Position + normal * (self:GetBallRadius() + 0.05)
	else
		self.ball.Position = self.ball.Position + displacement
	end

	local groundY = self:GetGroundYAtPosition(self.ball.Position)
	if groundY then
		self.ball.Position = Vector3.new(self.ball.Position.X, groundY + self:GetBallRadius(), self.ball.Position.Z)
	end

	if roll.Velocity.Magnitude < roll.StopThreshold then
		roll.Velocity = Vector3.new(0, 0, 0)
		self.Roll = nil
		self:SetState("Free")
		self.ball.Anchored = true
	end
end

function ballManager:GetGroundYAtPosition(position)
	self.HeightRaycastParams.FilterDescendantsInstances = {
		self.ball,
	}

	local origin = Vector3.new(position.X, position.Y + 50, position.Z)
	local direction = Vector3.new(0, -200, 0)

	local result = workspace:Raycast(origin, direction, self.HeightRaycastParams)
	if result then
		return result.Position.Y
	end

	return nil
end

function ballManager:SetState(state)
	local ok = self.FSM:Goto(state)
	if not ok then
		warn("[ballManager] transição recusada:", self.FSM.CurrentState, "->", state)
	end
	return ok
end

function ballManager:updateState(dt)
	self.FSM:Update(dt)

	if self:IsInMotion() and self:IsOutOfBounds(self.ball.Position) then
		self:ResetToArena("out_of_bounds")
	end
end

function ballManager:SetHolder(player)
	self.Holder = player
end

return ballManager
