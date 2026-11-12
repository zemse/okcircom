pragma circom 2.2.3;

// A function using a template operator (T2001).
function f(x) {
    var y;
    y <-- x;
    return y;
}

template RejectFunctionTemplateElement() {
    signal input a;
    signal output o;
    o <== f(a);
}

component main = RejectFunctionTemplateElement();
