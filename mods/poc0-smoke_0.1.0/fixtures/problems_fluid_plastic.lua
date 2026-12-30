-- Embedded copy of fixtures/problems/fluid-plastic.json (byte-identical), so the game can read it
return [==[{
  "description": "M13: plastic bars from petroleum gas (by pipe) and coal (by belt): chemical plants",
  "output": {
    "item": "plastic-bar",
    "rate": "1",
    "position": {
      "x": 29.5,
      "y": 10.5
    },
    "direction": 4
  },
  "inputs": [
    {
      "item": "coal",
      "position": {
        "x": 0.5,
        "y": 10.5
      },
      "direction": 4
    }
  ],
  "fluid_inputs": [
    {
      "fluid": "petroleum-gas",
      "position": {
        "x": 0.5,
        "y": 3.5
      }
    }
  ],
  "area": [
    [
      0,
      0
    ],
    [
      30,
      22
    ]
  ],
  "tiers": {
    "machine": "assembling-machine-2",
    "belt": "transport-belt",
    "underground": "underground-belt",
    "inserter": "inserter"
  }
}]==]
