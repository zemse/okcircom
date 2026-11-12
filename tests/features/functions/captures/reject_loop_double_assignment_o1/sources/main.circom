pragma circom 2.2.3;

// A loop assigning the same signal in two iterations (T3001).
template RejectLoopDoubleAssignment() {
    signal input a;
    signal output o[2];
    for (var i = 0; i < 3; i++) {
        o[i % 2] <== a + i;
    }
}

component main = RejectLoopDoubleAssignment();
