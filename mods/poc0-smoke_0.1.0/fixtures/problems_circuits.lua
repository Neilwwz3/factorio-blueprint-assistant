-- Embedded copy of fixtures/problems/circuits.json (byte-identical), so the game can read it
return [==[{
  "description": "Golden case (F7): electronic circuits from iron and copper plate input ports",
  "output": { "item": "electronic-circuit", "rate": "3/2", "position": { "x": 19.5, "y": 0.5 }, "direction": 4 },
  "inputs": [
    { "item": "iron-plate", "position": { "x": 0.5, "y": 0.5 }, "direction": 4 },
    { "item": "copper-plate", "position": { "x": 0.5, "y": 2.5 }, "direction": 4 }
  ],
  "area": [[0, 0], [20, 20]],
  "tiers": {
    "machine": "assembling-machine-2",
    "belt": "transport-belt",
    "underground": "underground-belt",
    "inserter": "inserter"
  }
}
]==]
