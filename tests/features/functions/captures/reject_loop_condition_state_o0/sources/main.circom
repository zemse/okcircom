pragma circom 2.2.3;

// An unknown loop in the first branch leaves its condition state on top, so the else branch marks
// that state instead of the if's: the two assignments no longer compare as alternatives (T3001).
template RejectLoopConditionState() {
    signal input a;
    signal output x;
    var j = 0;
    if (a == 0) {
        x <-- 1;
        while (j < a) {
            j++;
        }
    } else {
        x <-- 2;
    }
    x * a === 0;
}

component main = RejectLoopConditionState();
