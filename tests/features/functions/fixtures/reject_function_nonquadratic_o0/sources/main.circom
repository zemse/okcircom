pragma circom 2.2.3;

// A function result of degree three constrained directly (T3001).
function cube(x) {
    var r = 1;
    for (var i = 0; i < 3; i++) {
        r = r * x;
    }
    return r;
}

template RejectFunctionNonquadratic() {
    signal input a;
    signal output o;
    o <== cube(a);
}

component main = RejectFunctionNonquadratic();
