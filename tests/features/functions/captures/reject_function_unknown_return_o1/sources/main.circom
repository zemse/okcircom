pragma circom 2.2.3;

// A function returning under a condition unknown at compile time yields a non-quadratic value, here
// constrained (T3001).
function f(x) {
    if (x == 0) {
        return 1;
    }
    return 2;
}

template RejectFunctionUnknownReturn() {
    signal input a;
    signal output o;
    o <== f(a) * a;
}

component main = RejectFunctionUnknownReturn();
