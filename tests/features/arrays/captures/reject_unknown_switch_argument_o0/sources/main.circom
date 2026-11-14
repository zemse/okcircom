pragma circom 2.2.3;

// An inline switch over arrays with a condition unknown at constraint generation is one value there, so
// indexing it in the function is out of bounds.
function sum2(a) {
    return a[0] + 10 * a[1];
}

template SwitchArgument() {
    signal input i;
    signal output o;
    var a[2] = [1, 2];
    var b[2] = [3, 4];
    o <-- sum2(i == 0 ? a : b);
}

component main = SwitchArgument();
