pragma circom 2.2.3;
pragma custom_templates;

// The main component is a custom template called with inline arrays: the gate keeps the argument values of
// the call in parameter name order, an array parameter changed in the body included.
template custom Main(z, arr, b) {
    signal input a;
    signal output o;
    arr[0][1] = 7;
    o <-- a * arr[1][0] + z + b + arr[0][1];
}

component main {public [a]} = Main(3, [[1, 2], [5, 6]], 9);
