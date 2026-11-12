pragma circom 2.2.3;

// A signal declared inside a loop body (T2011).
template RejectLoopSignalDeclaration() {
    signal input a;
    signal output o;
    for (var i = 0; i < 2; i++) {
        signal t;
        t <== a * i;
    }
    o <== a;
}

component main = RejectLoopSignalDeclaration();
