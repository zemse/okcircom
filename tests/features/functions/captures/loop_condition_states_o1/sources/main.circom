pragma circom 2.2.3;

// The reference's `while` pushes one condition state and pops one per finished iteration: a loop that
// never iterates leaves its state behind and an unknown loop inside a branch takes the else marker.
// Assignments in both branches still compare as alternatives here.
template LoopConditionStates(n) {
    signal input a;
    signal output x;
    signal output y[n];
    signal z;
    var j = 0;
    for (var i = 0; i < 0; i++) {
        j += i;
    }
    if (a == 0) {
        while (j < a) {
            j++;
        }
        x <-- 1;
    } else {
        x <-- 2;
    }
    for (var i = 0; i < n; i++) {
        y[i] <== a * i;
        if (a == i) {
            j = j + 1;
        }
    }
    z <-- j;
    x * a === z;
}

component main = LoopConditionStates(3);
