pragma circom 2.2.3;

// A function with a path without return; a loop never counts as returning (T2015).
function f(x) {
    if (x > 0) {
        return 1;
    }
    while (x < 3) {
        return 2;
    }
}

template RejectFunctionMissingReturn() {
    signal input a;
    signal output o;
    o <== a * f(2);
}

component main = RejectFunctionMissingReturn();
