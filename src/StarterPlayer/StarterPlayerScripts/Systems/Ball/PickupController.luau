local Players = game:GetService("Players")
local ProximityPromptService = game:GetService("ProximityPromptService")

local THICKNESS = 6 -- grossura do contorno, em pixels

local PickupController = {}

function PickupController:Start()
	local balls = workspace:WaitForChild("Balls")

	local gui = Instance.new("BillboardGui")
	gui.Size = UDim2.fromScale(2.1, 2.1) -- em studs; a bola tem 2
	gui.AlwaysOnTop = true
	gui.ResetOnSpawn = false
	gui.Enabled = false

	local ring = Instance.new("Frame")
	ring.Size = UDim2.fromScale(1, 1)
	ring.BackgroundTransparency = 1
	ring.Parent = gui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(1, 0) -- deixa redondo
	corner.Parent = ring

	local stroke = Instance.new("UIStroke")
	stroke.Color = Color3.fromRGB(0, 255, 0)
	stroke.Thickness = THICKNESS
	stroke.Parent = ring

	gui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")

	ProximityPromptService.PromptShown:Connect(function(prompt)
		local ball = prompt.Parent
		if ball and ball.Parent == balls then
			gui.Adornee = ball
			gui.Enabled = true
		end
	end)

	ProximityPromptService.PromptHidden:Connect(function(prompt)
		if prompt.Parent == gui.Adornee then
			gui.Enabled = false
			gui.Adornee = nil
		end
	end)
end

return PickupController
