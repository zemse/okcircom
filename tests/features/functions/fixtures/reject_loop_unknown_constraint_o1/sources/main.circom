pragma circom 2.2.3;

// A constraint inside a loop whose condition is unknown at compile time (T2005).
template RejectLoopUnknownConstraint() {
    signal input a;
    signal output o;
    var i = 0;
    while (i < a) {
        o <== a * a;
        i++;
    }
}

component main = RejectLoopUnknownConstraint();
