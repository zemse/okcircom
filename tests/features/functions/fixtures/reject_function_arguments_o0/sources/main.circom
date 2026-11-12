pragma circom 2.2.3;

// A function called with the wrong number of arguments (T2012).
function f(x, y) {
    return x + y;
}

template RejectFunctionArguments() {
    signal input a;
    signal output o;
    o <== f(a);
}

component main = RejectFunctionArguments();
