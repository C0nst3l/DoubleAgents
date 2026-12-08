export const STORY_TEXT = Object.freeze({
  intro_1: 'Welcome, Soldiers of the Rebel Alliance. Over the next several days we will be sneaking behind enemy lines, taking out as much of their resources as possible.',
  intro_2: 'Word is there are Double Agents who have snuck into our armies, and each night they are taking the lives of our soldiers. If you catch them, then you know what to do...',
  advance_1: 'At first light, your column slips beyond the last friendly outpost. The enemy road is quiet, but fresh tracks cross yours in the mud. By nightfall, every soldier is exhausted and ready to rest.',
  advance_2: 'You push through a shattered checkpoint and leave the main road behind. A distant searchlight sweeps the hills while the radio crackles with a voice no one recognizes. The march has taken its toll; the camp settles into uneasy rest.',
  advance_3: 'Past the checkpoint, the landscape opens into miles of burnt farmland. Supply wagons stand abandoned, their cargo scattered, and a signal flare burns somewhere beyond the ridge. Your tired unit makes camp before darkness closes in.',
  advance_4: 'The alliance reaches the river crossing, where the bridges are gone and the water carries the glow of distant fires. Someone has marked a safe route through the reeds, though nobody admits to leaving the sign. The soldiers are worn down and need rest.',
  advance_5: 'Enemy territory tightens around the trail. Overhead, aircraft circle without lights; ahead, a ruined command post bears the alliance insignia crossed out from within. No one speaks as the weary survivors prepare to sleep.',
  advance_6: 'At the edge of the inner perimeter, the ground trembles with artillery and the sky turns copper. Your last safe route is closing, and every shadow seems to move with purpose. The exhausted soldiers take shelter for one final night.',
});

export function getStoryText(storyKey) {
  const text = STORY_TEXT[storyKey];
  if (!text) throw new Error('The server selected an unknown story passage.');
  return text;
}
