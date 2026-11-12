pragma circom 2.2.3;

// Two returns of different dimensions (T2045).
function f(x) {
    var r[2];
    if (x > 1) {
        return x;
    }
    return r;
}

template RejectFunctionReturnDimensions() {
    signal input a;
    signal output o;
    o <== a * f(2);
}

component main = RejectFunctionReturnDimensions();
